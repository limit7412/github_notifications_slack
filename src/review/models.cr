require "json"

module Review
  # GitHub API の応答のうち、未レビュー PR の集計に使う項目だけを持つモデル。
  # 通知側の Github モジュールとは取得する API も項目も違うため、別に定義する。

  class User
    include JSON::Serializable

    getter login : String = ""
    getter html_url : String = ""

    def initialize(@login = "", @html_url = "")
    end

    def to_link : Link
      Link.new html_url, login
    end
  end

  class Organization
    include JSON::Serializable

    getter login : String = ""

    def initialize(@login = "")
    end
  end

  class Team
    include JSON::Serializable

    getter slug : String = ""
    # GET /user/teams の応答に含まれる所属 Organization。
    # PR の requested_teams には含まれないため nil になりうる。
    getter organization : Organization?
    # ネストされたチームの親（直近の 1 階層だけ）。
    getter parent : Team?

    def initialize(@slug = "", @organization = nil, @parent = nil)
    end
  end

  class Repo
    include JSON::Serializable

    getter name : String = ""
    getter full_name : String = ""
    getter owner : User?

    def initialize(@name = "", @full_name = "", @owner = nil)
    end
  end

  class Label
    include JSON::Serializable

    getter name : String = ""

    def initialize(@name = "")
    end
  end

  class PullBase
    include JSON::Serializable

    getter repo : Repo?

    def initialize(@repo = nil)
    end
  end

  class Pull
    include JSON::Serializable

    getter html_url : String = ""
    getter title : String = ""
    getter? draft : Bool = false
    getter user : User?
    getter assignees : Array(User) = [] of User
    getter requested_reviewers : Array(User) = [] of User
    getter requested_teams : Array(Team) = [] of Team
    getter labels : Array(Label) = [] of Label
    getter base : PullBase?

    def initialize(
      @html_url = "",
      @title = "",
      @draft = false,
      @user = nil,
      @assignees = [] of User,
      @requested_reviewers = [] of User,
      @requested_teams = [] of Team,
      @labels = [] of Label,
      @base = nil,
    )
    end

    # names のいずれかのラベルが付いているか。names は小文字に揃えた集合を渡す。
    def any_label?(names : Set(String)) : Bool
      labels.any? { |label| names.includes? label.name.strip.downcase }
    end

    def to_pull_item : PullItem
      PullItem.new(
        repo: base.try(&.repo).try(&.full_name) || "",
        pull: Link.new(html_url, title),
        from: user.try(&.to_link),
      )
    end
  end

  # 以下は送信先（Slack / Discord）に依存しない通知のモデル。
  # リンクは URL と表示テキストを分けて持ち、記法への変換は Poster の実装が行う。

  record Link, url : String, text : String

  record PullItem, repo : String, pull : Link, from : Link?

  # 通知の 1 区分。Slack の attachment 1 つ、Discord の embed 1 つに当たる。
  record Section, title : String, color : String, pulls : Array(PullItem)

  record Message, mention : Bool, text : String, sections : Array(Section)

  # 区分の色（"#RRGGBB"）。
  module Color
    CRIMSON     = "#dc143c"
    DARK_ORANGE = "#ff8c00"
    DODGER_BLUE = "#1e90ff"
    GRAY        = "#d8d8d8"

    # PR がある区分は指定の色、無い区分は灰色にする。
    def self.select(active : Bool, color : String) : String
      active ? color : GRAY
    end
  end
end
