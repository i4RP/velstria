import Foundation
import VelstriaCore

// 担当: 統合（契約）。フィールド追加は Codable 互換（Optional か既定値付き）で行うこと。
// ロジックは Services/ 側に置き、このファイルはデータ定義のみ。

enum AppLanguage: String, Codable, CaseIterable, Identifiable {
    case system, ja, en
    var id: String { rawValue }
}

enum GraphicsQuality: Int, Codable, CaseIterable, Identifiable {
    case low, medium, high
    var id: Int { rawValue }
}

enum FrameRateOption: Int, Codable, CaseIterable, Identifiable {
    case fps30 = 30, fps60 = 60
    var id: Int { rawValue }
}

enum JoystickMode: Int, Codable, CaseIterable, Identifiable {
    /// 固定位置スティック。
    case fixed
    /// 触れた位置に出現。
    case floating
    var id: Int { rawValue }
}

enum SkillCastMode: Int, Codable, CaseIterable, Identifiable {
    /// タップで自動照準発動、ドラッグで手動照準。
    case smart
    /// 常にドラッグ照準（離して発動）。
    case manual
    var id: Int { rawValue }
}

enum AttackButtonSlot: String, CaseIterable, Identifiable {
    case top, center, bottom
    var id: String { rawValue }
}

enum AgeBracket: Int, Codable, CaseIterable, Identifiable {
    case under13, age13to15, age16to19, adult
    var id: Int { rawValue }

    /// 月間課金上限（円）。nil = 上限なし。
    var monthlySpendLimitJPY: Int? {
        switch self {
        case .under13, .age13to15: return 5_000
        case .age16to19: return 10_000
        case .adult: return nil
        }
    }
}

struct GameSettings: Codable, Equatable {
    /// 音量の既定（MLBB と同じく最初から鳴る）。
    static let defaultBGMVolume: Double = 0.5
    static let defaultSFXVolume: Double = 0.7

    var language: AppLanguage = .system
    /// BGM は既定 50%（MLBB と同じく最初から鳴る）。2026-10-05〜10-20 は開発中のため既定 0（ミュート）だった（移行 v4 → v5 で戻す）。
    var bgmVolume: Double = GameSettings.defaultBGMVolume
    var bgmTrack: String = "menu"
    /// 効果音は既定 70%（2026-10-20 に全部の効果音を録音の音にしたので戻した）。設定画面・一時停止メニューで変えられる。
    var sfxVolume: Double = GameSettings.defaultSFXVolume
    var voiceVolume: Double = 0.8
    var hapticsEnabled = true
    var graphicsQuality: GraphicsQuality = .medium
    /// Applies to the next offline three-lane match. New and existing profiles start at Canyon
    /// (12/01: Canyon の俯瞰の見え方の方が良いため既定を戻した。保存キーを改め、旧版の Seaside の保存も Canyon から始める).
    var battleStage: MatchStage = .canyon
    var frameRate: FrameRateOption = .fps60
    var showDamageNumbers = true
    var joystickMode: JoystickMode = .floating
    var skillCastMode: SkillCastMode = .smart
    /// 中央ボタンの優先対象（HP 割合が低い敵 / 実質 HP が最も低い目標 / 最も近い目標）。既存の保存データのキーを維持する。
    var attackPriority: TargetPriority = .lowestHealth
    var topAttackPriority: TargetPriority = .structuresFirst
    var bottomAttackPriority: TargetPriority = .minionsFirst
    /// ヒーローロック: 中央ボタンで、射程内の敵ヒーローを先に狙い、直近に狙ったヒーローを追い続ける。
    var heroLock = true
    /// アクティブモンスターの判別: 中央ボタンで、まだ戦っていない中立モンスターを（ほかに対象があれば）狙わない。
    var activeMonsterDetection = false
    /// 1.0 = 既定。0.8〜1.3。
    var cameraZoom: Double = 1.0
    /// 通常プレイを一人称にする（試験中。既定は俯瞰の三人称: 一人称は後ろからの攻撃に気付けない）。
    var firstPersonView = false
    var leftHandedLayout = false
    /// 色覚サポート（チーム色を青/橙にし、形状マーカーを強調）。
    var colorblindMode = false
    /// HUD の不透明度 0.5〜1.0
    var hudOpacity: Double = 1.0
    var subtitlesEnabled = true
    var notificationsEnabled = false
    var autoLevelSkills = false
    var showRecommendedItems = true

    /// 中央ボタンで選べる優先対象（MLBB の「優先して狙う対象」）。
    static let centerAttackPriorities: [TargetPriority] = [.lowestHealthPercent, .lowestHealth, .nearest]

    func attackPriority(for slot: AttackButtonSlot) -> TargetPriority {
        switch slot {
        case .top: return topAttackPriority
        case .center: return attackPriority
        case .bottom: return bottomAttackPriority
        }
    }

    private enum CodingKeys: String, CodingKey {
        case language, bgmVolume, bgmTrack, sfxVolume, voiceVolume, hapticsEnabled
        case battleStage = "battleStageV2"
        case graphicsQuality, frameRate, showDamageNumbers, joystickMode, skillCastMode
        case attackPriority, topAttackPriority, bottomAttackPriority, heroLock, activeMonsterDetection
        case cameraZoom, firstPersonView, leftHandedLayout, colorblindMode, hudOpacity, subtitlesEnabled
        case notificationsEnabled, autoLevelSkills, showRecommendedItems
    }
}

extension GameSettings {
    /// 旧版にない設定だけを初期値で補い、保存済みの選択はそのまま読み込む。
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        language = try values.decodeIfPresent(AppLanguage.self, forKey: .language) ?? language
        bgmVolume = try values.decodeIfPresent(Double.self, forKey: .bgmVolume) ?? bgmVolume
        bgmTrack = try values.decodeIfPresent(String.self, forKey: .bgmTrack) ?? bgmTrack
        sfxVolume = try values.decodeIfPresent(Double.self, forKey: .sfxVolume) ?? sfxVolume
        voiceVolume = try values.decodeIfPresent(Double.self, forKey: .voiceVolume) ?? voiceVolume
        hapticsEnabled = try values.decodeIfPresent(Bool.self, forKey: .hapticsEnabled) ?? hapticsEnabled
        graphicsQuality = try values.decodeIfPresent(GraphicsQuality.self, forKey: .graphicsQuality) ?? graphicsQuality
        battleStage = try values.decodeIfPresent(MatchStage.self, forKey: .battleStage) ?? battleStage
        frameRate = try values.decodeIfPresent(FrameRateOption.self, forKey: .frameRate) ?? frameRate
        showDamageNumbers = try values.decodeIfPresent(Bool.self, forKey: .showDamageNumbers) ?? showDamageNumbers
        joystickMode = try values.decodeIfPresent(JoystickMode.self, forKey: .joystickMode) ?? joystickMode
        skillCastMode = try values.decodeIfPresent(SkillCastMode.self, forKey: .skillCastMode) ?? skillCastMode
        attackPriority = try values.decodeIfPresent(TargetPriority.self, forKey: .attackPriority) ?? attackPriority
        topAttackPriority = try values.decodeIfPresent(TargetPriority.self, forKey: .topAttackPriority) ?? topAttackPriority
        bottomAttackPriority = try values.decodeIfPresent(TargetPriority.self, forKey: .bottomAttackPriority) ?? bottomAttackPriority
        // 中央ボタンの選択肢は 3 つになった。旧版で選んでいた「ヒーロー / ミニオン / タワー優先」は実質 HP が最も低い目標へ移す
        if !Self.centerAttackPriorities.contains(attackPriority) { attackPriority = .lowestHealth }
        heroLock = try values.decodeIfPresent(Bool.self, forKey: .heroLock) ?? heroLock
        activeMonsterDetection = try values.decodeIfPresent(Bool.self, forKey: .activeMonsterDetection) ?? activeMonsterDetection
        // カメラ距離は利用者が変えられない（UI を隠した）。以前に保存された値は読み込まない。
        firstPersonView = try values.decodeIfPresent(Bool.self, forKey: .firstPersonView) ?? firstPersonView
        leftHandedLayout = try values.decodeIfPresent(Bool.self, forKey: .leftHandedLayout) ?? leftHandedLayout
        colorblindMode = try values.decodeIfPresent(Bool.self, forKey: .colorblindMode) ?? colorblindMode
        hudOpacity = try values.decodeIfPresent(Double.self, forKey: .hudOpacity) ?? hudOpacity
        subtitlesEnabled = try values.decodeIfPresent(Bool.self, forKey: .subtitlesEnabled) ?? subtitlesEnabled
        notificationsEnabled = try values.decodeIfPresent(Bool.self, forKey: .notificationsEnabled) ?? notificationsEnabled
        autoLevelSkills = try values.decodeIfPresent(Bool.self, forKey: .autoLevelSkills) ?? autoLevelSkills
        showRecommendedItems = try values.decodeIfPresent(Bool.self, forKey: .showRecommendedItems) ?? showRecommendedItems
    }
}

/// エンブレムのセット 1 つの所持状態（MLBB: 新規は通常共通エンブレムだけを持ち、ほかの 6 つはマジックダストで解放する）。
/// 保存の無いセットは EmblemService.progress の既定（新規 = 通常共通だけ解放済みの Lv1、旧版から引き継いだプレイヤー =
/// 全セット解放済みの Lv60）。解放・強化は EmblemService（docs/EMBLEMS.md「解放・レベル・入手」）。
struct EmblemSetProgress: Codable, Equatable {
    var unlocked: Bool = false
    var level: Int = EmblemProgression.startLevel

    init(unlocked: Bool = false, level: Int = EmblemProgression.startLevel) {
        self.unlocked = unlocked
        self.level = EmblemCatalog.clampLevel(level)
    }

    private enum CodingKeys: String, CodingKey { case unlocked, level }

    /// 欠けたキー・範囲外のレベルを直して読む（欠けたキーは未解放・Lv1。旧版のデータは ProfileMigrator が全部書いてから読む）。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let u: Bool? = try? c.decodeIfPresent(Bool.self, forKey: .unlocked)
        let lv: Int? = try? c.decodeIfPresent(Int.self, forKey: .level)
        unlocked = u ?? false
        level = EmblemCatalog.clampLevel(lv ?? EmblemProgression.startLevel)
    }
}

enum RankTier: Int, Codable, CaseIterable, Comparable, Identifiable {
    case warrior, elite, master, grandmaster, epic, legend, mythic
    var id: Int { rawValue }
    static func < (a: RankTier, b: RankTier) -> Bool { a.rawValue < b.rawValue }
}

/// ランク（Mobile Legends と同じ規則。RankService・SeasonService）。正はクラウド（relay の RankAccount）で、これは端末の写し。
struct RankState: Codable, Equatable {
    var tier: RankTier = .warrior
    /// 段位（大きいほど下。ウォリアー/エリートは 3〜1、マスターは 4〜1、それ以上は 5〜1）。ミシックは常に 1。
    var division: Int = 3
    /// 段位内の星。ミシックでは累計の星（25 で Hミシック・50 で Gミシック・100 で Iミシック）。
    var stars: Int = 0
    /// 旧版の名残（使わない）。
    var points: Int = 0
    /// 最高到達のティア（シーズンをまたいで下がらない。到達報酬・実績の基準）。
    var highestTier: RankTier = .warrior
    /// このシーズンの勝ち数・負け数（新しいシーズンで 0）。
    var seasonWins: Int = 0
    var seasonLosses: Int = 0
    /// 受け取り済みのランク報酬（tier rawValue）。
    var claimedTierRewards: [Int] = []
    /// スターポイント（勝利でたまる。ティアの満タン RankService.starPointCap で星 +1。ミシックには無い）。
    var starPoints: Int = 0
    /// 保護ポイント（敗北でたまる。ティアの満タン RankService.protectionCap で次の敗北の星を守る）。
    var protectionPoints: Int = 0
    var highestMythicStars: Int = 0
    /// シーズン（MLBB と同じ番号。SeasonService）。新しい記録は今のシーズン、旧版のデータ（項目なし）は最初のシーズン（S42）。
    var season: Int = SeasonService.season(at: Date())
    /// このシーズンの最高ティア（シーズン報酬の基準。新しいシーズンで下げた後のティアから）。
    var seasonHighestTier: RankTier = .warrior
    /// シーズン報酬のメールを送った最後のシーズン（同じシーズンを二度送らない）。
    var rewardedSeason: Int = 0
    /// 終わったシーズンで、報酬のメールをまだ送っていないもの（SeasonService.deliverRewards が送って消す）。
    var endedSeasons: [SeasonRecord] = []

    init(tier: RankTier = .warrior, division: Int = 3, stars: Int = 0, points: Int = 0) {
        self.tier = tier
        self.division = division
        self.stars = stars
        self.points = points
        self.highestTier = tier
        self.seasonHighestTier = tier
    }

    private enum CodingKeys: String, CodingKey {
        case tier, division, stars, points, highestTier, seasonWins, seasonLosses, claimedTierRewards
        case starPoints, protectionPoints, highestMythicStars
        case season, seasonHighestTier, rewardedSeason, endedSeasons
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tier = try c.decodeIfPresent(RankTier.self, forKey: .tier) ?? .warrior
        division = try c.decodeIfPresent(Int.self, forKey: .division) ?? 3
        stars = try c.decodeIfPresent(Int.self, forKey: .stars) ?? 0
        points = try c.decodeIfPresent(Int.self, forKey: .points) ?? 0
        highestTier = try c.decodeIfPresent(RankTier.self, forKey: .highestTier) ?? tier
        seasonWins = try c.decodeIfPresent(Int.self, forKey: .seasonWins) ?? 0
        seasonLosses = try c.decodeIfPresent(Int.self, forKey: .seasonLosses) ?? 0
        claimedTierRewards = try c.decodeIfPresent([Int].self, forKey: .claimedTierRewards) ?? []
        starPoints = try c.decodeIfPresent(Int.self, forKey: .starPoints) ?? 0
        protectionPoints = try c.decodeIfPresent(Int.self, forKey: .protectionPoints) ?? 0
        highestMythicStars = try c.decodeIfPresent(Int.self, forKey: .highestMythicStars) ?? 0
        // シーズン制の前のデータは S42（最初のシーズン。それまでの最高到達がこのシーズンの最高）
        let savedSeason = try c.decodeIfPresent(Int.self, forKey: .season) ?? SeasonService.firstSeason
        season = max(SeasonService.firstSeason, savedSeason)
        seasonHighestTier = try c.decodeIfPresent(RankTier.self, forKey: .seasonHighestTier) ?? highestTier
        rewardedSeason = try c.decodeIfPresent(Int.self, forKey: .rewardedSeason) ?? 0
        endedSeasons = try c.decodeIfPresent([SeasonRecord].self, forKey: .endedSeasons) ?? []
        // 旧規則（全ティア III〜I・星 3）からの読み替え: 段位・星を新しい形の範囲に収める
        division = min(max(1, division), RankService.divisions(tier))
        if tier != .mythic { stars = min(max(0, stars), RankService.maxStars(tier)) }
        // 旧規則（ポイントの満タンが全ティア 700）からの読み替え: ティアの満タンに収める
        RankService.fitPoints(&self)
    }
}

struct HeroCareer: Codable, Equatable {
    var matches = 0
    var wins = 0
    var kills = 0
    var deaths = 0
    var assists = 0
    var mvps = 0
}

struct CareerStats: Codable, Equatable {
    var matches = 0
    var wins = 0
    var kills = 0
    var deaths = 0
    var assists = 0
    var mvps = 0
    var totalDamage: Double = 0
    var totalGold: Double = 0
    var longestWinStreak = 0
    var currentWinStreak = 0
    var pentaKills = 0
    var perHero: [String: HeroCareer] = [:]
    // 観戦（報酬・戦績の対象外。最後まで見た試合・リプレイを 1 件につき 1 回だけ数える）
    /// 最後まで観戦した試合（AI 同士・オンラインの観戦席）。
    var spectatedMatches = 0
    /// 最後まで見たリプレイ。
    var replaysWatched = 0
    /// 数えた観戦・リプレイの試合時間の合計（秒）。
    var watchedSeconds: Double = 0
}

/// 戦績 1 件（最新 50 件保持）。
struct MatchRecord: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var date: Date
    var mode: MatchMode
    var difficulty: Difficulty
    var won: Bool?
    var duration: Double
    var heroID: String
    var kills: Int
    var deaths: Int
    var assists: Int
    var creepScore: Int
    var gold: Double
    var damageToHeroes: Double
    var grade: String
    var isMVP: Bool
    var items: [String]
    /// 保存済みリプレイ（ReplayMeta.id）。
    var replayID: UUID?
    var summary: MatchSummary?
    /// ランク戦の前後のランク（過去の戦績のカードの「IV★0 » IV★1」。ランク戦以外・旧版の記録は nil）。
    var rankBefore: PublicRank? = nil
    var rankAfter: PublicRank? = nil
}

extension PublicRank {
    /// 端末のランクの位置（ティア・段位・星）。
    init(_ r: RankState) {
        self.init(tier: r.tier.rawValue, division: r.division, stars: r.stars)
    }
}

/// リプレイの出どころ（一覧の絞り込み・表示用）。
enum ReplaySource: String, Codable, CaseIterable {
    /// 自分の対戦（通常戦・ランク戦・乱闘。報酬の対象と同じ）。
    case standard
    /// AI 同士の観戦（人間のいない構成）。
    case spectate
    /// カスタム（人間がいる AI 対戦）。
    case custom
    /// オンライン対戦。
    case online
    /// ファイルから取り込んだリプレイ。
    case imported

    /// 構成から出どころを決める（取り込みは呼び出し側で指定）。
    static func of(_ config: MatchConfig) -> ReplaySource {
        if config.mode == .online { return .online }
        if !config.players.isEmpty && config.players.allSatisfy({ $0.controller == .bot }) { return .spectate }
        if config.mode == .custom { return .custom }
        return .standard
    }
}

struct ReplayMeta: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var date: Date
    var fileName: String
    var mode: MatchMode
    var heroID: String?
    var won: Bool?
    var duration: Double
    // 以下は後から追加（旧版のメタには無い。init(from:) で既定値を補う）
    /// 利用者が付けた名前（nil = 自動の表示名）。
    var name: String?
    /// お気に入り（保存数の上限の対象外）。
    var isFavorite = false
    /// 記録時のシミュレーション版数・形式版数（nil = 旧版のメタで未確認。一覧を開いた時にファイルから補う）。
    var simVersion: Int?
    var formatVersion: Int?
    var source: ReplaySource = .standard
    /// 持ち主の座席（config.players の添字。再生開始時の追従対象）。AI 同士は nil。
    var ownerSeat: Int?
    /// 勝利チーム（引き分け・不明は nil）。
    var winner: Team?
    var seed: UInt64?
    /// 10 人のヒーロー（config.players の順: Blue 5 → Red 5）。
    var heroIDs: [String]?
    /// 記録の中身のキー（構成の全体・長さ・入力の数。ReplayArchiveService.contentKey）。重複の判定に使う。nil = 旧版のメタ。
    var contentKey: String?
    var stage: MatchStage?

    init(id: UUID = UUID(), date: Date, fileName: String, mode: MatchMode, heroID: String?, won: Bool?, duration: Double,
         name: String? = nil, isFavorite: Bool = false, simVersion: Int? = nil, formatVersion: Int? = nil,
         source: ReplaySource? = nil, ownerSeat: Int? = nil, winner: Team? = nil, seed: UInt64? = nil, heroIDs: [String]? = nil,
         contentKey: String? = nil, stage: MatchStage? = nil) {
        self.id = id
        self.date = date
        self.fileName = fileName
        self.mode = mode
        self.heroID = heroID
        self.won = won
        self.duration = duration
        self.name = name
        self.isFavorite = isFavorite
        self.simVersion = simVersion
        self.formatVersion = formatVersion
        self.source = source ?? ReplayMeta.defaultSource(mode: mode)
        self.ownerSeat = ownerSeat
        self.winner = winner
        self.seed = seed
        self.heroIDs = heroIDs
        self.contentKey = contentKey
        self.stage = stage
    }

    /// 旧版のメタの出どころ（旧版は報酬対象の対戦しか保存しなかった。観戦は AI 同士）。
    static func defaultSource(mode: MatchMode) -> ReplaySource {
        switch mode {
        case .spectate: return .spectate
        case .custom: return .custom
        case .online: return .online
        default: return .standard
        }
    }

    /// 再生できるか（nil = 版数が未確認）。
    var isPlayable: Bool? {
        guard let simVersion else { return nil }
        return simVersion == MatchConfig.currentSimVersion && (formatVersion ?? ReplayData.currentFormatVersion) == ReplayData.currentFormatVersion
    }

    private enum CodingKeys: String, CodingKey {
        case id, date, fileName, mode, heroID, won, duration
        case name, isFavorite, simVersion, formatVersion, source, ownerSeat, winner, seed, heroIDs, contentKey, stage
    }
}

extension ReplayMeta {
    /// 旧版のメタ（追加フィールドなし）も読めるよう、欠けたキーは既定値で補う。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try c.decode(MatchMode.self, forKey: .mode)
        self.init(id: try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
                  date: try c.decode(Date.self, forKey: .date),
                  fileName: try c.decode(String.self, forKey: .fileName),
                  mode: mode,
                  heroID: try c.decodeIfPresent(String.self, forKey: .heroID),
                  won: try c.decodeIfPresent(Bool.self, forKey: .won),
                  duration: try c.decodeIfPresent(Double.self, forKey: .duration) ?? 0,
                  name: try c.decodeIfPresent(String.self, forKey: .name),
                  isFavorite: try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false,
                  simVersion: try c.decodeIfPresent(Int.self, forKey: .simVersion),
                  formatVersion: try c.decodeIfPresent(Int.self, forKey: .formatVersion),
                  source: try? c.decodeIfPresent(ReplaySource.self, forKey: .source),
                  ownerSeat: try c.decodeIfPresent(Int.self, forKey: .ownerSeat),
                  winner: try c.decodeIfPresent(Team.self, forKey: .winner),
                  seed: try c.decodeIfPresent(UInt64.self, forKey: .seed),
                  heroIDs: try c.decodeIfPresent([String].self, forKey: .heroIDs),
                  contentKey: try c.decodeIfPresent(String.self, forKey: .contentKey),
                  stage: try c.decodeIfPresent(MatchStage.self, forKey: .stage))
    }
}

/// 観戦の準備画面の選択（次に開いた時に復元する）。
struct SpectatePreferences: Codable, Equatable {
    var map: SpectateMap = .standard
    /// チーム別の AI 難易度（nil = プロフィールの既定難易度）。
    var blueDifficulty: Difficulty?
    var redDifficulty: Difficulty?
    /// 再生速度（BattleController.spectatorSpeeds のいずれか）。
    var speed: Double = 1
    /// 視界（nil = 全体が見える）。
    var vision: Team?
    /// 自動カメラ。
    var director = true
    /// 最大試合時間（分）。0 = マップの既定。
    var maxMinutes = 0

    private enum CodingKeys: String, CodingKey {
        case map, blueDifficulty, redDifficulty, speed, vision, director, maxMinutes
    }
}

extension SpectatePreferences {
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        map = (try? c.decodeIfPresent(SpectateMap.self, forKey: .map)) ?? map
        blueDifficulty = try? c.decodeIfPresent(Difficulty.self, forKey: .blueDifficulty)
        redDifficulty = try? c.decodeIfPresent(Difficulty.self, forKey: .redDifficulty)
        speed = (try? c.decodeIfPresent(Double.self, forKey: .speed)) ?? speed
        vision = try? c.decodeIfPresent(Team.self, forKey: .vision)
        director = (try? c.decodeIfPresent(Bool.self, forKey: .director)) ?? director
        maxMinutes = (try? c.decodeIfPresent(Int.self, forKey: .maxMinutes)) ?? maxMinutes
    }
}

/// 観戦・リプレイの視聴記録（同じ試合・リプレイを何度見ても 1 回。報酬は無い）。
struct WatchLog: Codable, Equatable {
    /// 数えた試合のキー（新しい順、最大 WatchLog.maxKeys 件）。
    var countedKeys: [String] = []
    /// 今週（ISO 週キー）の集計。週が変われば 0 から数え直す。
    var weekKey = ""
    var weekSpectated = 0
    var weekReplays = 0

    static let maxKeys = 300

    private enum CodingKeys: String, CodingKey {
        case countedKeys, weekKey, weekSpectated, weekReplays
    }
}

extension WatchLog {
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        countedKeys = (try? c.decodeIfPresent([String].self, forKey: .countedKeys)) ?? []
        weekKey = (try? c.decodeIfPresent(String.self, forKey: .weekKey)) ?? ""
        weekSpectated = (try? c.decodeIfPresent(Int.self, forKey: .weekSpectated)) ?? 0
        weekReplays = (try? c.decodeIfPresent(Int.self, forKey: .weekReplays)) ?? 0
    }
}

struct AchievementProgress: Codable, Equatable {
    var progress: Double = 0
    var unlockedAt: Date?
    var claimed = false
}

struct MissionProgress: Codable, Equatable, Identifiable {
    var id: String
    var progress: Int = 0
    var claimed = false
}

struct MissionState: Codable, Equatable {
    /// "yyyy-MM-dd"（端末ローカル日付）。
    var dayKey: String = ""
    var daily: [MissionProgress] = []
    var weeklyKey: String = ""
    var weekly: [MissionProgress] = []
}

struct PassState: Codable, Equatable {
    var seasonID: String = "S1"
    var xp: Int = 0
    var hasPremium = false
    var claimedFree: [Int] = []
    var claimedPremium: [Int] = []
}

/// ライジング（対 AI の勝ち上がりラダー）の進行。
struct RisingProgress: Codable, Equatable {
    /// 次に挑戦するステージ（0 始まり。ladder.count に達したら踏破）。
    var stageIndex = 0
    /// これまでの到達最高ステージ。
    var bestStageIndex = 0
    /// 報酬受取済みのステージ（二重付与防止）。
    var claimedStages: [Int] = []
    var seasonID = "R1"
}

struct MailAttachment: Codable, Equatable {
    /// magicDust = マジックダスト（エンブレムの解放・強化）、emblemFragment = エンブレムの欠片（refID = セット ID。EmblemSetID.rawValue）。
    /// 生の値は保存データに入るので変えない（足す時は後ろに。旧版のデータは知っている種類だけなので読める）。
    enum Kind: String, Codable { case coin, gem, cosmetic, hero, passXP, magicDust, emblemFragment }
    var kind: Kind
    var amount: Int = 0
    var refID: String?
}

/// 最近一緒に遊んだ人（MLBB のフレンドの「最近」。フレンド申請・名刺の入口）。
struct RecentPlayer: Codable, Equatable, Identifiable {
    var code: String
    var name: String
    var at: Date
    var id: String { code }
}

enum RecentPlayers {
    static let limit = 50

    /// 一緒に遊んだ人を足す（自分・不正なコードは除く。同じ人は新しい日時と名前で先頭へ）。
    static func record(_ players: [(code: String, name: String)], into list: inout [RecentPlayer], me: String, now: Date) {
        for p in players where p.code != me && FriendCode.isValid(p.code) {
            list.removeAll { $0.code == p.code }
            list.insert(RecentPlayer(code: p.code, name: p.name, at: now), at: 0)
        }
        if list.count > limit { list.removeLast(list.count - limit) }
    }
}

/// メールの種類（MLBB のメールの左のタブ: 重要なお知らせ・システム・通報の結果・受信箱・ギフト）。
enum MailCategory: String, Codable, CaseIterable {
    case important, system, report, inbox, gift
}

struct MailItem: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var date: Date
    var title: String
    var body: String
    var attachments: [MailAttachment] = []
    var read = false
    var claimed = false
    var expiresAt: Date?
    /// 重要（MLBB 2.2.16 の印。赤い点は未読の重要メールにも付く）。運営のメールだけ。古い保存データには無い。
    var important: Bool?
    /// 運営のメールの ID（重複を除く。端末で作ったメールは nil）。
    var opsID: String?
    /// 種類（nil = 端末で作ったメール。画面は添付があればギフト、無ければシステムとして扱う）。
    var category: MailCategory?
}

/// 課金の付与台帳（Transaction.id で冪等化）。
struct PurchaseRecord: Codable, Equatable, Identifiable {
    var id: UInt64 { transactionID }
    var transactionID: UInt64
    var productID: String
    var gemsGranted: Int
    var priceJPY: Int
    var date: Date
    var revoked = false
}

/// ゲーム内通貨での購入記録（SKU 単位の購入回数）。
struct StorePurchaseCount: Codable, Equatable {
    var sku: String
    var count: Int
}

struct Profile: Codable, Equatable {
    /// 4: エンブレムの解放・レベル（v3 までのプレイヤーは全セット解放済みの Lv60 のまま。ProfileMigrator）。
    var schemaVersion = 5
    var playerID: String = UUID().uuidString
    var displayName: String = ""
    var createdAt = Date()
    var avatarHeroID: String = HeroRoster.defaultHeroID
    /// 国・地域（ISO 3166 の 2 文字。アカウント作成時の端末の地域。ロード画面のカードの国旗）。旧版のセーブは読み込み時に補う。
    var countryCode: String? = CountryFlag.deviceRegion

    // オンボーディング
    var acceptedTermsVersion: Int = 0
    var ageBracket: AgeBracket?
    var onboardingCompleted = false
    var tutorialCompleted = false
    var firstResourcePrepared = false

    // 成長
    var accountLevel = 1
    var accountXP = 0

    // 通貨
    var starlightCoin = 0
    /// 無償 AstralGem（ゲーム内報酬）。
    var freeGem = 0
    /// 有償 AstralGem（課金で購入）。
    var paidGem = 0
    /// マジックダスト（MLBB のマジックダスト。エンブレムの解放・強化に使う。課金では買えない）。
    var magicDust = 0

    // 所持
    /// 最初から持つヒーロー（オンボーディングヒーロー。HeroRoster.starterHeroIDs）。
    var ownedHeroIDs: [String] = HeroRoster.starterHeroIDs
    var ownedCosmeticIDs: [String] = []
    /// heroID → cosmeticID（HeroSkin）
    var equippedSkins: [String: String] = [:]
    var equippedRecall: String?
    var equippedSpawn: String?
    var equippedKillEffect: String?
    var equippedAvatarFrame: String?
    /// エモート 4 枠。
    var equippedEmotes: [String] = []
    var storePurchases: [StorePurchaseCount] = []

    // ロードアウト
    // エンブレム（MLBB のエンブレム画面。旧版のルーン runePages / selectedRunePage はもう読まない）
    /// セット ID（EmblemSetID.rawValue）→ そのセットに付けた天賦（level は使わない。レベルは emblemSetProgress）。
    /// 無いセットはセットの既定の天賦（EmblemCatalog.defaultLoadout）。
    var emblemTalents: [String: EmblemLoadout] = [:]
    /// セット ID → 解放とレベル。無いセットは EmblemService.progress の既定（新規は通常共通だけ解放済みの Lv1）。
    var emblemSetProgress: [String: EmblemSetProgress] = [:]
    /// セット ID → そのセットのエンブレムの欠片（通常共通は欠片を使わない。最大レベルのセットの欠片はマジックダストになる）。
    var emblemFragments: [String: Int] = [:]
    /// 無料のエンブレム宝箱（4 時間ごと・2 回分まで）。
    var emblemChest = EmblemChestState()
    /// エンブレムの解放・レベルより前（schemaVersion 3 以前）から遊んでいるプレイヤー。保存の無いセットも解放済みの Lv60 とする
    /// （テスターが今の強さを失わないように。ProfileMigrator が全セットを書き込む）。
    var emblemGrandfathered = false
    /// エンブレム画面で開いているセット。
    var selectedEmblemSet: String = EmblemSetID.common.rawValue
    /// heroID → そのヒーローに付けたエンブレム（一括設定で保存。無ければ選んだバトルプランのエンブレム）。試合では PlayerSlot.emblem になる。
    var heroEmblems: [String: EmblemLoadout] = [:]
    var defaultSpells: [String] = ["BS01", "BS03"]
    /// heroID → スペル 2 つ（未設定は defaultSpells）
    var heroSpells: [String: [String]] = [:]
    /// heroID → 装備 ID 列（カスタムビルド）
    var customBuilds: [String: [String]] = [:]
    /// heroID → 選んだバトルプランの添字（ItemSystem.heroPlans。未設定は「有効」のプラン）。試合では PlayerSlot.buildPlan になる。
    var heroBuildPlans: [String: Int] = [:]
    var lastPickedHeroID: String?
    /// モード選択で最後に選んだモード（MatchModeCategory.rawValue）。ロビーの大ボタンの文字になる（MLBB と同じ）。
    var lastMatchMode: String?
    var preferredDifficulty: Difficulty = .normal

    // 競技・記録
    var rank = RankState()
    var career = CareerStats()
    var matchHistory: [MatchRecord] = []
    var replays: [ReplayMeta] = []
    /// 観戦・リプレイの視聴記録（重複して数えないためのキーと今週の集計）。
    var watchLog = WatchLog()
    /// 観戦の準備画面の選択（マップ・難易度・速度・視界・自動カメラ・最大時間）。
    var spectatePreferences = SpectatePreferences()
    // ゲームモードの進行・記録
    var rising = RisingProgress()
    /// マジックチェスの最高順位（1 が最良。未プレイは nil）。
    var magicChessBestPlacement: Int?
    var magicChessMatches = 0
    var achievements: [String: AchievementProgress] = [:]
    var missions = MissionState()
    var pass = PassState()
    var lastFirstWinDayKey: String = ""

    // ログイン・メール
    var lastLoginDayKey: String = ""
    var loginStreak = 0
    var totalLoginDays = 0
    var mail: [MailItem] = []
    var readNoticeIDs: [String] = []
    /// 受け取った運営のメールの ID（OpsMailService。消したメールをもう一度入れない）。
    var seenOpsMailIDs: [String] = []

    // 課金
    var purchaseLedger: [PurchaseRecord] = []
    /// "yyyy-MM" → 当月課金額（円）
    var monthlySpendJPY: [String: Int] = [:]

    var settings = GameSettings()

    // フレンド（オンライン。FeatureFlags.lanMatch が有効な時だけ使う。設計は FriendHub）
    /// 自分のフレンドコード（8 文字。相手に渡す公開の ID）。
    var friendCode: String = FriendCode.generate()
    /// フレンド受信箱の鍵（本人だけの秘密。中継は最初に繋いだ鍵でコードの持ち主を決める）。
    var inboxKey: String = FriendInboxKey.generate()
    var friends: [Friend] = []
    /// 届いて、まだ答えていないフレンド申請（FriendHub.incomingRequests。最大 20）。
    var incomingFriendRequests: [FriendRequest] = []
    /// 最近一緒に遊んだ人（オンラインの試合の相手と味方。新しい順に最大 50。RecentPlayers）。
    var recentPlayers: [RecentPlayer] = []
    /// 自分から申請して、承認を待っている相手のコード。
    var outgoingFriendRequests: [String] = []
    /// 申請した日時（outgoingFriendRequests のコード → 日時）。申請から 14 日を過ぎたら送り直さずに取り下げる
    /// （中継の預かりの期限と同じ。FriendHub.outgoingRequestLifetime）。
    var outgoingFriendRequestDates: [String: Date] = [:]
    /// このフレンドコードで中継サーバーに登録したことがあるか（フレンドの受信箱に繋いだ・クラウドのランクを預けた）。
    /// 「全データを削除」などで中継の受信箱とランクも消すかの判断に使う（FriendHub.hasServerData）。
    var inboxRegistered = false
    /// ブロックしたプレイヤー（フレンドコード単位。申請・招待を受け取らず、自分の部屋に入れない。設定 > プライバシーで解除）。
    var blockedPlayers: [BlockedPlayer] = []
    /// クラウドのランクが古い（同意を取り消した後に端末で進めた）。次に同意した時、預け直す前にクラウドのランクを消す
    /// （残したままだと、預け直しで中継の古いランクに戻ってしまう。AppModel.pullCloudRank）。
    var cloudRankStale = false
    /// 同意したオンライン機能のルール（コミュニティガイドライン・利用規約のオンラインの条項）の版。
    /// FeatureFlags.currentOnlineRulesVersion 未満の間はオンライン機能を使えず、フレンドの受信箱へも繋がない（OnlineAccess）。
    var acceptedOnlineRulesVersion = 0
    /// アカウント（パスワード・Game Center の連携・クラウド保存。CloudAccountService）。中継の状態の写し。
    var account = AccountLinkState()

    var totalGem: Int { freeGem + paidGem }
}
