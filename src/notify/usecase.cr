require "../github/owner_filter"
require "../github/repository"
require "../github/usecase"
require "./repository"
require "../runtime/lambda"

module Notify
  class Usecase
    def initialize(
      @github_repo : Github::NotificationRepository,
      @github_uc : Github::Usecase,
      @poster : Notify::PostRepository,
      @owner_filter : Github::OwnerFilter = Github::OwnerFilter.new,
    )
    end

    def check_notifications
      # 取得スナップショット。取得フィルタ（before）と全件送信後の既読化境界
      # （last_read_at）に同じ値を使うことで、取得して送信した集合と既読化される
      # 集合を一致させる（issue #100）。
      # 秒に切り詰めるのは、両者の一致をシリアライズ精度（現状はどちらも秒単位の
      # RFC 3339）に依存させないため。サブセカンドの解釈差による取りこぼしを
      # 構造的に防ぐ。
      fetched_at = Time.utc.at_beginning_of_second

      # updated_at 昇順にソートしてから送信することで、送信済み分を
      # last_read_at で都度既読化できるようにする（issue #94）。
      fetched = @github_repo.find_notifications_unread(fetched_at)

      # 対象外の owner の通知は送らず、既読にもしない（INCLUDE_OWNERS /
      # EXCLUDE_OWNERS）。未読のまま残すので、同じアカウントの通知を受け持つ
      # 別の関数がそれを取得できる。
      notifications = fetched
        .select { |item| @owner_filter.allows? item.repository.owner.login }
        .sort_by!(&.updated_at)

      skipped = fetched.size - notifications.size
      Serverless::Lambda.print_log "skip #{skipped} notifications by owner filter" if skipped.positive?

      return {msg: "ok"} if notifications.empty?

      # pretext は reason（なぜ通知されたか）を反映した文言になる（issue #96）。
      notices = notifications.map { |item| @github_uc.build_message item }

      # チャンク送信が成功するたび、そこまでに送信済みの通知だけを既読化する。
      # 途中で失敗しても送信済み分は既読化済みなので、未送信分だけが次回
      # 再取得され、前半チャンクの重複投稿が起きない。
      send_split notices do |sent_count|
        mark_read_through notifications, sent_count, fetched_at
      end

      {msg: "ok"}
    end

    # 重要度の高い通知（メンション対象）とそれ以外を、別々の投稿に分けて送る
    # （issue #120）。
    #
    # 両者が同じ投稿に混ざると、`@channel` が付いていても、どれが自分宛てなのかは
    # 投稿を開くまで分からない。important? が切り替わる位置で投稿を区切ると、
    # `@channel` の付く投稿には自分宛ての通知だけが入る。
    #
    # 区切るのは並べ替えではなく分割なので、メッセージは updated_at 昇順のまま
    # 送られる。既読化は「送信済みは常に先頭からのプレフィックス」であることに
    # 依存しているため（mark_read_through 参照）、順序は保つ必要がある。
    #
    # 送信先アダプタを包むデコレータにする案もあったが、委譲先の静的型に
    # デコレータ自身が含まれ、yield するブロックのインライン展開が無限再帰して
    # コンパイルできない。累計の正しさは既読化の境界と表裏なので、
    # mark_read_through と同じ場所に置く。
    private def send_split(notices : Array(Message), & : Int32 ->)
      sent = 0

      # important? が同じ値で連続する区間ごとに投稿する。
      notices.chunks(&.important?).each do |(_, run)|
        # アダプタが yield するのは区間内の累計なので、直前までの区間の合計を
        # 足して全体の累計に直す。呼び出し側から見える値は分割前と変わらない。
        @poster.send_messages(run) do |count|
          yield sent + count
        end

        # 送信の失敗は例外になる契約なので、正常に戻った時点で区間は全件送信済み。
        sent += run.size
      end
    end

    # 昇順ソート済み notifications の先頭 sent_count 件（＝送信済み）までを既読化する。
    #
    # PUT /notifications の last_read_at は排他的境界で、updated_at < last_read_at
    # のスレッドだけが既読化される（等値は未読のまま残る。issue #100 で実 API
    # 検証済み）。これを前提に境界を選ぶ。
    # - 未送信が残る場合: 境界は未送信先頭の updated_at。排他的なので未送信先頭
    #   自身は巻き込まれず、それより前に更新された送信済みは全て既読化される。
    #   同一秒がチャンク境界を跨いだ送信済み分は未読に残り次回再送される
    #   （稀な重複を許容して通知の取りこぼしを避ける）。
    # - 全件送信済みの場合: 境界は取得スナップショット fetched_at。送信済み最新の
    #   updated_at を境界にすると排他的比較でその通知自身が既読化されず毎分再送
    #   され続けるため（issue #100 の症状）、取得フィルタと同じ fetched_at まで
    #   進める。スナップショット以降の新着は未読のまま次回取得される。
    private def mark_read_through(notifications : Array(Github::Notification), sent_count : Int32, fetched_at : Time)
      return if sent_count <= 0

      # sent_count は poster 実装（外部境界）から渡るため、通知件数で丸めて
      # 想定外の値でも安全に扱えるようにする。
      sent_count = {sent_count, notifications.size}.min
      next_unsent = notifications[sent_count]?

      last_read_at = next_unsent.try(&.updated_at) || fetched_at

      unless @owner_filter.active?
        @github_repo.notification_to_read last_read_at
        return
      end

      mark_read_by_repository notifications.first(sent_count), last_read_at
    end

    # 送信済みの通知があるリポジトリごとに既読化する。owner で絞り込んでいるときは、
    # 対象外の owner の通知を未読のまま残すため、アカウント全体の既読化を使わない。
    #
    # 境界の選び方は全体の既読化と変わらない。絞り込みは owner 単位なので、
    # 対象リポジトリの通知はすべて notifications に含まれ、境界より前に更新された
    # ものは送信済みである。未送信だけのリポジトリには既読化する通知が無いので
    # 呼ばない。
    #
    # 送信済みの全リポジトリを毎回呼ぶのは、前回の境界と同時刻で未読に残った
    # 送信済み通知を、境界が進んだ時点で既読にするため。
    private def mark_read_by_repository(sent : Array(Github::Notification), last_read_at : Time)
      names = sent.compact_map do |item|
        name = item.repository.full_name.try(&.presence)
        # full_name が無いと API のパスを作れない。GitHub の応答には必ず含まれるので、
        # 止めずにログへ残す。
        Serverless::Lambda.print_log "notification without repository full_name; cannot mark as read" unless name
        name
      end

      names.uniq.each do |name|
        @github_repo.repository_notifications_to_read name, last_read_at
      end
    end
  end
end
