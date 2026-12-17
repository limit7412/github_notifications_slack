require "../spec_helper"
require "../../src/github/owner_filter"

describe Github::OwnerFilter do
  describe ".parse_owners" do
    it "カンマ区切りを小文字の集合にし、空白と空要素を読み捨てる" do
      Github::OwnerFilter.parse_owners(" Octo-Org, limit7412 ,,").should eq Set{"octo-org", "limit7412"}
    end

    it "未設定なら空集合にする" do
      Github::OwnerFilter.parse_owners(nil).should be_empty
    end
  end

  describe "#active?" do
    it "どちらも未設定なら絞り込まない" do
      Github::OwnerFilter.parse(nil, nil).active?.should be_false
      Github::OwnerFilter.parse("", " , ").active?.should be_false
    end

    it "どちらかを指定すれば絞り込む" do
      Github::OwnerFilter.parse("octo-org", nil).active?.should be_true
      Github::OwnerFilter.parse(nil, "octo-org").active?.should be_true
    end
  end

  describe "#allows?" do
    it "未設定ならすべての owner を対象にする" do
      filter = Github::OwnerFilter.new
      filter.allows?("octo-org").should be_true
      filter.allows?(nil).should be_true
    end

    it "INCLUDE_OWNERS に挙げた owner だけを対象にする" do
      filter = Github::OwnerFilter.parse("octo-org", nil)
      filter.allows?("octo-org").should be_true
      filter.allows?("limit7412").should be_false
    end

    it "EXCLUDE_OWNERS に挙げた owner を対象から外す" do
      filter = Github::OwnerFilter.parse(nil, "octo-org")
      filter.allows?("octo-org").should be_false
      filter.allows?("limit7412").should be_true
    end

    it "両方に同じ owner があれば除外を優先する" do
      filter = Github::OwnerFilter.parse("octo-org,limit7412", "octo-org")
      filter.allows?("octo-org").should be_false
      filter.allows?("limit7412").should be_true
    end

    it "大文字小文字を区別しない" do
      Github::OwnerFilter.parse("Octo-Org", nil).allows?("octo-ORG").should be_true
      Github::OwnerFilter.parse(nil, "Octo-Org").allows?("octo-ORG").should be_false
    end

    it "login の無い通知は INCLUDE_OWNERS があれば対象外、EXCLUDE_OWNERS だけなら対象にする" do
      Github::OwnerFilter.parse("octo-org", nil).allows?(nil).should be_false
      Github::OwnerFilter.parse(nil, "octo-org").allows?(nil).should be_true
    end
  end
end
