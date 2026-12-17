module Github
  # 通知を、リポジトリの owner（Organization またはユーザーの login）で絞り込む条件。
  #
  # include が空でなければ、そこに挙げた owner の通知だけを対象にする。
  # exclude に挙げた owner の通知は対象から外す。両方に同じ owner があれば除外を
  # 優先する。除外したい owner を include に書き足しても通知が届かないようにするため。
  struct OwnerFilter
    def initialize(@include : Set(String) = Set(String).new, @exclude : Set(String) = Set(String).new)
    end

    # 環境変数 INCLUDE_OWNERS / EXCLUDE_OWNERS の値から組み立てる。
    def self.parse(include_raw : String?, exclude_raw : String?) : OwnerFilter
      new parse_owners(include_raw), parse_owners(exclude_raw)
    end

    # カンマ区切りの owner 名を集合にする。規則は EXCLUDE_LABELS
    # （Github::Usecase.parse_labels）と同じで、小文字に揃え、前後の空白と空要素を
    # 読み捨てる。GitHub の login は大文字小文字を区別しない。
    def self.parse_owners(raw : String?) : Set(String)
      return Set(String).new unless raw

      raw.split(',').map(&.strip.downcase).reject(&.empty?).to_set
    end

    # 絞り込みの指定があるか。無ければ全通知が対象になる。
    def active? : Bool
      !@include.empty? || !@exclude.empty?
    end

    # owner の通知を対象にするか。
    # login を取れなかった通知は、include を指定していれば対象外、exclude だけなら
    # 対象になる。どちらの一覧にも照合できないため。
    def allows?(owner : String?) : Bool
      name = owner.try(&.downcase) || ""
      return false if @exclude.includes?(name)

      @include.empty? || @include.includes?(name)
    end
  end
end
