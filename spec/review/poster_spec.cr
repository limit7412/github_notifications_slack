require "../spec_helper"
require "../../src/review/poster"

# 送信された本文を記録するだけの webhook クライアント。
private class RecordingClient < Webhook::Client
  getter bodies = [] of String

  def initialize
    super("test", "https://example.com/webhook")
  end

  def post(body : String)
    @bodies << body
  end
end

private def item(title : String, from : String? = "alice")
  Review::PullItem.new(
    repo: "octo/repo",
    pull: Review::Link.new("https://github.com/octo/repo/pull/1", title),
    from: from.try { |login| Review::Link.new "https://github.com/#{login}", login },
  )
end

private def section(title : String, pulls : Array(Review::PullItem), color = "#dc143c")
  Review::Section.new title, color, pulls
end

private def message(sections : Array(Review::Section), mention = false, text = "text")
  Review::Message.new mention, text, sections
end

private def post_slack(message : Review::Message)
  client = RecordingClient.new
  Review::SlackPoster.new(client).post message
  client.bodies.size.should eq 1
  Slack::Post.from_json(client.bodies.first).attachments
end

private def post_discord(message : Review::Message)
  client = RecordingClient.new
  Review::DiscordPoster.new(client).post message
  client.bodies.map { |body| Discord::Post.from_json body }
end

describe Review::SlackPoster do
  it "sends the text as a header attachment followed by one attachment per section" do
    attachments = post_slack message([
      section("reviewer", [item("First"), item("Second", from: nil)]),
      section("assign", ([] of Review::PullItem), color: "#d8d8d8"),
    ])

    attachments.size.should eq 3
    attachments[0].pretext.should eq "text"
    attachments[0].fallback.should eq "text"
    attachments[0].color.should be_nil
    attachments[1].title.should eq "reviewer"
    attachments[1].color.should eq "#dc143c"
    attachments[1].text.should eq(
      "[octo/repo] <https://github.com/octo/repo/pull/1|First> (from <https://github.com/alice|alice>)\n" \
      "[octo/repo] <https://github.com/octo/repo/pull/1|Second>"
    )
    attachments[2].title.should eq "assign"
    attachments[2].text.should eq ""
  end

  it "mentions the channel in the header only" do
    attachments = post_slack message([section("reviewer", [item("First")])], mention: true)

    attachments[0].pretext.should eq "<!channel> text"
    attachments[0].fallback.should eq "text"
    attachments[1].pretext.should be_nil
  end

  it "sends only the header when there are no sections" do
    post_slack(message([] of Review::Section)).size.should eq 1
  end
end

describe Review::DiscordPoster do
  it "sends the text as content and one embed per section" do
    posts = post_discord message([
      section("reviewer", [item("First"), item("Second", from: nil)]),
      section("assign", ([] of Review::PullItem), color: "#d8d8d8"),
    ])

    posts.size.should eq 1
    posts[0].content.should eq "text"
    posts[0].embeds.map(&.title).should eq ["reviewer", "assign"]
    posts[0].embeds[0].color.should eq 0xdc143c
    posts[0].embeds[0].description.should eq(
      "[octo/repo] [First](https://github.com/octo/repo/pull/1) (from [alice](https://github.com/alice))\n" \
      "[octo/repo] [Second](https://github.com/octo/repo/pull/1)"
    )
    posts[0].embeds[1].description.should be_nil
  end

  it "mentions everyone in the content" do
    posts = post_discord message([section("reviewer", [item("First")])], mention: true)

    posts[0].content.should eq "@everyone text"
  end

  # embed が無い日も、本文だけは送る。
  it "sends the content without embeds when there are no sections" do
    posts = post_discord message([] of Review::Section)

    posts.size.should eq 1
    posts[0].content.should eq "text"
    posts[0].embeds.should be_empty
  end

  # 一覧が description の上限を超えても、PR を切り捨てない。
  it "splits a long section into several embeds and posts without dropping pulls" do
    pulls = Array.new(200) { |i| item("Pull request number #{i}") }

    posts = post_discord message([section("reviewer", pulls)])
    embeds = posts.flat_map(&.embeds)

    embeds.size.should be > 1
    embeds.compact_map(&.title).should eq ["reviewer"]
    embeds.each { |embed| embed.description.to_s.size.should be <= Discord::DESCRIPTION_LIMIT }
    embeds.flat_map(&.description.to_s.lines).size.should eq 200

    posts.size.should be > 1
    posts.each do |post|
      post.embeds.size.should be <= Discord::EMBEDS_PER_MESSAGE
      post.embeds.sum(&.char_count).should be <= Discord::TOTAL_CHARS_LIMIT
    end
    posts.compact_map(&.content).should eq ["text"]
  end

  it "puts at most ten embeds in a post" do
    sections = Array.new(12) { |i| section("section #{i}", ([] of Review::PullItem)) }

    posts = post_discord message(sections)

    posts.map(&.embeds.size).should eq [10, 2]
  end

  it "truncates a single line longer than the description limit" do
    posts = post_discord message([section("reviewer", [item("x" * 5000)])])

    posts[0].embeds[0].description.to_s.size.should eq Discord::DESCRIPTION_LIMIT
  end
end
