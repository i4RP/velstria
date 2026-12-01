import Combine
import os
import QuartzCore
import RealityKit
import UIKit
import VelstriaCore

// 担当: battle-renderer。
// ARView の所有者。SceneEvents.Update 毎に controller.frame(dt:) → 描画同期を行う（ゲームループの駆動役）。
// 地面テクスチャはメインスレッド外で生成し（ロード画面から先行して始め、試合をまたいで使い回す）、準備完了まで sim を進めない。
// 世界の構築後は WarmupScheduler が準備の段を複数フレームに分けて実行し、描画が落ち着いた合図で読み込み幕を上げる。
// プレイ中は AdaptiveQuality（画質の自動調整）がフレーム時間・端末温度・低電力モードを見て、ユーザー設定を上限に画質を上下させる。
// Core の破壊で試合が終わったら、ゲームカメラの上に Star Core の終幕のカメラ（CoreFinaleCamera.swift）を重ねる。
// 終幕は Core が壊れた通知を受けた時だけ流し、通知を受けずに終わった状態になった時（シーク・再同期・途中から観戦）は
// 引きの構図から始める（HUD も同じ規則でバナーから始める）。巻き戻して終わっていない状態に戻ればゲームカメラへ戻る。

@MainActor
final class BattleRenderer {
    let controller: BattleController
    /// ユーザーの画質設定（画質の自動調整の上限）。
    private(set) var settings: RenderSettings
    /// 画質の自動調整の結果（実際に描画へ反映している値。settings を超えない）。
    private(set) var governed: AdaptiveQuality.Output
    private var governor: AdaptiveQuality

    private var view: BattleRenderView?
    private var updateSubscription: Cancellable?
    private var eventToken: UUID?
    private var loadTask: Task<Void, Never>?
    private var pendingEvents: [SimEvent] = []
    /// presentationEpoch の追跡（不連続の後の作り直しと、前の時刻のイベントの破棄）。
    private var epochs = PresentationEpochs(epoch: 0)
    /// 最後に描画へ同期した sim の tick（一時停止中のコマ送りを描く）。
    private var syncedTick = -1

    private let anchor = AnchorEntity(world: .zero)
    private let rig = CameraRig()
    private let sun = DirectionalLight()
    private let fill = DirectionalLight()
    private let post: PostProcessor
    private var postAttached = false
    private var thermalObserver: NSObjectProtocol?
    private var powerObserver: NSObjectProtocol?
    private var world: BattleWorld?
    /// 幕の裏のウォームアップ（完了で nil）。
    private var scheduler: WarmupScheduler?
    private var warmupFrameIndex = 0
    /// SceneEvents.Update を受けた回数（後処理の取り付けを最初のフレームの後へ遅らせる）。
    private var updateCount = 0
    private var appliedFrameRate = 0
    private var wasPaused = false
    private var paceAccumulator: Double = 0
    /// 太陽の影を描いているか（ウォームアップでは両方の状態を描く）。
    private var sunShadowOn = false
    /// 影マップの範囲の倍率（観戦者が大きく引いた時だけ 1 より大きい。shadowExtentScale）。
    private var shadowScale: Float = 1
    /// Star Core の終幕（Core の破壊で試合が終わった後だけ）。
    private var finale: CoreFinaleRun?
    /// Core の破壊で試合が終わった通知が届いた（次に作る終幕を最初から流す）。
    private var finaleTriggered = false
    /// 終幕のカメラが描いている間の影の範囲（中心 world x・z と倍率）。nil = ゲームカメラに合わせる。
    private var finaleShadow: (center: SIMD2<Float>, scale: Float)?
    /// 終幕の撮り方の候補（地図だけで決まる重い検査。読み込み中に両チームの Core の分を作る）。
    private var finaleCandidates: [Team: [CoreFinaleShot.Candidate]] = [:]
    /// 終幕の空（読み込み中に作る。終幕の間だけ出す）。
    private var finaleSky: CoreFinaleSky?
    /// 端末本来の描画倍率（ウィンドウへ載った時に読む）と、適用中の倍率。
    private var nativeScale: CGFloat = 0
    private var appliedScale: Float = 1
    /// フレーム時間・ヒッチの集計（出荷ビルドでも常時。Perf/FrameStats.swift）。
    let frameStats: FrameStats
    private var loadStart: Double = 0
    private var buildStart: Double = 0
    private var liveStarted = false
    private var loadInterval: OSSignpostIntervalState?
    /// 読み込み・ウォームアップの段の所要と画質の自動調整の記録（PerfRun のレポートへ。上限付き）。
    private(set) var notes: [String] = []
    private static let maxNotes = 256
    #if DEBUG || SCREENSHOTS
    private var perfRun: PerfRun?
    #endif

    init(controller: BattleController, settings: RenderSettings) {
        let settings = BattleRenderer.effectiveUserSettings(settings)
        self.controller = controller
        self.settings = settings
        let info = ProcessInfo.processInfo
        var config = AdaptiveQuality.Config()
        #if DEBUG || SCREENSHOTS
        // 起動引数で自動起動した戦闘（tools/screenshots.sh）は、シミュレータの負荷で画質が揺れないようフレーム時間では動かさない
        // （-perfRun の計測では動かす）
        if DebugLaunch.args.contains("-battle") && (PerfRun.requestedSeconds == nil || DebugLaunch.args.contains("-visualReview")) {
            config.adaptsToFrameTime = false
        }
        #endif
        governor = AdaptiveQuality(user: settings, thermal: info.thermalState, lowPower: info.isLowPowerModeEnabled,
                                   config: config)
        governed = governor.output
        // 後処理のシェーダーはユーザー設定の段で作る（自動調整で一時的に切っていても、戻すときにコンパイルを待たない）
        // シミュレータでは後処理を使わない（renderCallbacks.postProcess が呼ばれず、コンパイルの CPU だけを食う）
        post = PostProcessor(settings: PostProcessor.isAvailable ? .preset(settings.quality.level) : .preset(.low),
                             antialiasing: controller.ctx.map.stageID == "canyon")
        post.apply(BattleRenderer.availablePost(governed.post))
        frameStats = FrameStats(frameRate: governed.settings.frameRate)
        pendingEvents.reserveCapacity(256)
        epochs = PresentationEpochs(epoch: controller.presentationEpoch)
    }

    /// 計測の起動引数（-perfQuality）を反映したユーザー設定。ロード画面の先行準備も同じ値を使う。
    static func effectiveUserSettings(_ s: RenderSettings) -> RenderSettings {
        #if DEBUG || SCREENSHOTS
        var s = s
        if let q = PerfRun.requestedQuality { s.quality = .preset(q) }
        return s
        #else
        return s
        #endif
    }

    // MARK: 構築

    func makeView() -> BattleRenderView {
        loadStart = CACurrentMediaTime()
        AssetLedger.beginLoading()
        loadInterval = FrameStats.signposter.beginInterval("battle.load")
        // 地面テクスチャ・マテリアルの Program・後処理のパイプラインを並行して作り始める（ロード画面で始めていれば受け取るだけ）
        BattlePreload.begin(render: settings, map: controller.ctx.map)
        let arView = ARView(frame: .zero, cameraMode: .nonAR, automaticallyConfigureSession: false)
        arView.renderOptions = [
            .disableMotionBlur, .disableDepthOfField, .disableCameraGrain, .disablePersonOcclusion,
            .disableFaceMesh, .disableGroundingShadows, .disableAREnvironmentLighting,
        ]
        // Canyon はマップの外を濃紺に沈める（10/26 の見た目。明るい空色だと縁から薄紫が漏れて視線が散る）
        arView.environment.background = .color(controller.ctx.map.stageID == "seaside" ? CoreFinaleSky.seasideBackgroundColor
                                               : UIColor(red: 0.03, green: 0.05, blue: 0.10, alpha: 1))
        arView.isUserInteractionEnabled = false
        arView.isMultipleTouchEnabled = false

        anchor.name = "battle"
        rig.camera.name = "camera"
        anchor.addChild(rig.camera)
        setupLights()
        arView.scene.addAnchor(anchor)

        let v = BattleRenderView(arView: arView)
        view = v
        v.setLoading(progress: 0, label: L("地形を生成中", "Generating terrain"))
        applyFrameRate()

        updateSubscription = arView.scene.subscribe(to: SceneEvents.Update.self) { [weak self] event in
            self?.onUpdate(deltaTime: event.deltaTime)
        }
        eventToken = controller.subscribe { [weak self] events in
            self?.receive(events)
        }
        // 端末温度・低電力モードは画質の自動調整へ（監視はここだけ）
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateThermalState() }
        }
        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePowerState() }
        }
        updateThermalState()
        updatePowerState()
        startLoading()
        return v
    }

    private func setupLights() {
        // 太陽: 左上奥から（影は右手前へ落ちる）
        let seaside = controller.ctx.map.stageID == "seaside"
        // Canyon は 10/26 の俯瞰向けの光（一人称向けに強めた暖色の光は霞んで見えた）
        sun.light.intensity = seaside ? 3900 : 3400
        sun.light.color = seaside ? UIColor(red: 1.0, green: 0.97, blue: 0.87, alpha: 1) : UIColor(red: 1.0, green: 0.96, blue: 0.88, alpha: 1)
        sun.look(at: .zero, from: [-0.55, 1.0, -0.45], relativeTo: nil)
        anchor.addChild(sun)
        // 補助光（青みの空色、影なし）
        fill.light.intensity = seaside ? 1250 : 900
        fill.light.color = UIColor(red: 0.62, green: 0.74, blue: 1.0, alpha: 1)
        fill.look(at: .zero, from: [0.6, 0.8, 0.7], relativeTo: nil)
        anchor.addChild(fill)
        applyShadows()
    }

    /// 影マップが覆う範囲（太陽に垂直な面での半径 m）。横長 iPhone（2.16:1）・ズーム 1.3 で画面に映る地面は
    /// 光の座標で半径 18.3 m（中心を shadowCenterOffset に置いた場合）+ 揺れの余白。
    nonisolated static let shadowHalfExtent: Float = 20
    /// 画面に映る地面を光の座標で囲んだ箱の中心（注視点からのずれ、ズーム 1 あたり。world x・z）。
    /// 太陽の向き・カメラの俯角 56°・縦画角 48°・2.16:1 から求めた値（同じ光線上なら地面のどの点でも同じ箱になる）。
    nonisolated static let shadowCenterOffset = SIMD2<Float>(-0.79, -6.11)
    /// 影マップの画素格子へ丸める刻み。2·範囲/256 は 256〜4096 px のどの解像度でも画素幅の整数倍になる。
    nonisolated static let shadowSnapStep: Float = 2 * shadowHalfExtent / 256
    /// 影マップの範囲が足りる倍率の上限（プレイヤーの設定の上限）。
    nonisolated static let shadowFixedZoom: Double = 1.3

    /// カメラの倍率 → 影マップの範囲の倍率。設定の範囲（≤ 1.3）では 1（従来どおり）。観戦者が引いた時は画面に映る地面を
    /// 覆うよう 0.1 刻みで広げる（刻むのは影の投影を作り直す回数を抑えるため。解像度は範囲に反比例して粗くなる）。
    nonisolated static func shadowExtentScale(forZoom zoom: Double) -> Float {
        guard zoom.isFinite else { return 1 }
        let need = zoom / shadowFixedZoom
        guard need > 1 + 1e-6 else { return 1 }
        return Float((need * 10).rounded(.up) / 10)
    }

    private func applyShadows() {
        setSunShadow(governed.settings.quality.shadows)
    }

    private func setSunShadow(_ on: Bool) {
        guard on != sunShadowOn else { return }
        sunShadowOn = on
        if on {
            // .automatic はカメラの視錐台へ毎フレーム合わせ直すため、カメラが動くと影の縁が這うように揺らぐ。
            // 範囲固定の正射影にして太陽を注視点へ追従させ、位置を画素格子に丸める（followSun）
            sun.shadow = BattleRenderer.sunShadow(scale: shadowScale)
            followSun()
        } else {
            sun.shadow = nil
        }
    }

    /// 範囲固定の正射影の影（scale = 範囲の倍率）。
    private static func sunShadow(scale: Float) -> DirectionalLightComponent.Shadow {
        DirectionalLightComponent.Shadow(
            shadowProjection: .fixed(zNear: 1, zFar: 100, orthographicScale: shadowHalfExtent * scale), depthBias: 1.6)
    }

    /// 太陽（影の投影の中心）を画面に映る地面の中心へ動かす。向きは固定で、光の座標の x・y を画素格子に丸める。
    /// 倍率は設定値ではなくカメラが実際に描いている距離から（減衰中・観戦者のピンチ・自動カメラの framing を含む。B27）。
    /// 終幕のカメラの間は Core の周り（CoreFinaleShot.shadowFrame）を覆う。
    private func followSun() {
        guard sunShadowOn else { return }
        let center: SIMD2<Float>, scale: Float
        if let shadow = finaleShadow {
            center = shadow.center
            scale = shadow.scale
        } else {
            let zoom = rig.currentZoom
            scale = BattleRenderer.shadowExtentScale(forZoom: zoom)
            center = rig.focus.value + BattleRenderer.shadowCenterOffset * Float(zoom)
        }
        if scale != shadowScale {
            shadowScale = scale
            sun.shadow = BattleRenderer.sunShadow(scale: scale)
        }
        let c = SIMD3<Float>(center.x, 0, center.y)
        sun.position = BattleRenderer.snappedSunPosition(center: c, orientation: sun.orientation,
                                                         step: BattleRenderer.shadowSnapStep * scale)
    }

    /// 光の右・上の軸で丸めた太陽の位置（中心から光の逆向きに 50 m 下がった点）。step = 画素格子の刻み。
    nonisolated static func snappedSunPosition(center c: SIMD3<Float>, orientation q: simd_quatf,
                                   step: Float = shadowSnapStep) -> SIMD3<Float> {
        let right = q.act([1, 0, 0]), up = q.act([0, 1, 0]), forward = q.act([0, 0, -1])
        let a = (simd_dot(c, right) / step).rounded() * step
        let b = (simd_dot(c, up) / step).rounded() * step
        return right * a + up * b + forward * (simd_dot(c, forward) - 50)
    }

    private func startLoading() {
        let map = controller.ctx.map
        let size = settings.quality.groundTextureSize
        let colorblind = settings.colorblind
        let quality = settings.quality
        // ステージ（docs/STAGE.md）は配置・配合マップを背景で作る（ロード画面の BattlePreload が先に始めている）。
        // 素材やシェーダーが使えず作れなかったときだけ従来の地面画像を使う
        let useStage = StageAssets.isBundled
        let state = useStage ? "stage" : GroundTextureCache.cached(map: map, size: size, colorblind: colorblind) != nil ? "cache hit"
            : GroundTextureCache.isGenerating(map: map, size: size, colorblind: colorblind) ? "prefetched" : "generated"
        let t0 = CACurrentMediaTime()
        loadTask = Task { [weak self] in
            var image: CGImage?
            if !useStage {
                image = await GroundTextureCache.image(map: map, size: size, colorblind: colorblind)
            } else if !(await StagePrep.ready(map: map, quality: quality)) {
                image = await GroundTextureCache.image(map: map, size: size, colorblind: colorblind)
            }
            // 構造物・ミニオンの生成モデル（読めなかった種類は手続きメッシュのまま）
            let s0 = CACurrentMediaTime()
            await StructureAssets.load()
            let structureMs = (CACurrentMediaTime() - s0) * 1000
            guard let self, !Task.isCancelled else { return }
            self.note(String(format: "structure models %d, waited %.0f ms", StructureAssets.loadedModels.count, structureMs))
            self.note(String(format: "ground %@ (%d²), waited %.0f ms", state, size, (CACurrentMediaTime() - t0) * 1000))
            self.buildWorld(groundImage: image)
        }
    }

    private func buildWorld(groundImage: CGImage?) {
        guard world == nil, let view else { return }
        buildStart = CACurrentMediaTime()
        // プール（放出体・軌跡・環境パーティクル）はユーザーが選んだ画質の上限で作り、自動調整の値はその後で反映する。
        // 低電力モード・高温で始まった試合でも、画質が戻った時に作らずに軌跡・演出を出せるようにする
        let w = BattleWorld(controller: controller, settings: settings, groundImage: groundImage,
                            arView: view.arView, overlay: view.combatText)
        if governed.settings != settings { w.apply(settings: governed.settings) }
        anchor.addChild(w.root)
        if let fx = view.effekseer {
            // Effekseer の効果: この試合に出るヒーローの分だけ読む（幕の裏。ヒーローごとの効果が無ければ旧来の演出のまま）
            let heroIDs = Set(controller.state.units.compactMap { $0.hero?.heroID })
            let t0 = CACurrentMediaTime()
            fx.loadBundledEffects(heroes: heroIDs)
            note(String(format: "effekseer load %d effects, %.0f ms", fx.effectNames.count, (CACurrentMediaTime() - t0) * 1000))
            w.attach(effekseer: EffekseerDirector(overlay: fx, units: w.units, projectiles: w.projectiles))
            // 実機の後処理（中・高画質）が使える時は、後処理の中で描く（3D に隠れる・ブルーム・歪み）。準備ができるまでと
            // 後処理が無い時（シミュレータ・低画質・自動の切り下げ）は重ね描き（drawEffekseer が毎フレーム決める）
            if PostProcessor.isAvailable { post.attachEffekseer(fx.runtime) }
        }
        world = w
        // Star Core の終幕の空と撮り方の候補（地図の検査）は幕の裏で作っておく（決着の瞬間に作らない）
        let f0 = CACurrentMediaTime()
        let sky = CoreFinaleSky(seaside: controller.ctx.map.stageID == "seaside")
        anchor.addChild(sky.entity)
        finaleSky = sky
        let map = controller.ctx.map
        for team in Team.players {
            finaleCandidates[team] = CoreFinaleShot.candidates(core: worldPosition(map.core(team)), map: map)
        }
        note(String(format: "core finale prep %.0f ms", (CACurrentMediaTime() - f0) * 1000))
        // 最初のフレームで追従対象へカメラを合わせる
        w.updateCamera(rig: rig, dt: 0, snap: true)
        note(String(format: "world build %.0f ms", (CACurrentMediaTime() - buildStart) * 1000))
        // 幕の裏の準備を複数フレームに分けて実行し、描画が落ち着いてから幕を上げる（固定フレーム数では上げない）。
        // 影はユーザー設定で有効なら自動調整が切り替えうるので、両方の状態を描いておく
        // 演出の撮影は、加算・模様の Program を待ってから幕を上げる（CI のシミュレータは作るのが遅いことがあり、
        // 幕に間に合わないと試合中ずっと従来の材質になって比較にならない）
        #if DEBUG
        var waitsForFXPrograms = DebugLaunch.value(after: "-fxCapture") != nil
        #else
        var waitsForFXPrograms = false
        #endif
        #if DEBUG || TESTER_TOOLS
        // 内部ビルドの演出チェック（FXCheck）も同じ
        if FXCheckSession.shared.currentHero != nil { waitsForFXPrograms = true }
        #endif
        var warmupConfig = WarmupScheduler.Config()
        if waitsForFXPrograms { warmupConfig.hardCap = 60 }
        scheduler = WarmupScheduler(steps: w.makeWarmupPlan(), targetInterval: 1 / Double(max(1, governed.settings.frameRate)),
                                    warmShadowVariants: settings.quality.shadows, gates: warmupGates(), config: warmupConfig)
        warmupFrameIndex = 0
        view.setLoading(progress: 0.15, label: L("戦場を構築中", "Building battlefield"))
        // ウィンドウへ載った後に改めて指定する（載る前の指定は描画ループに反映されない）
        appliedFrameRate = 0
        applyFrameRate()
    }

    /// 幕を上げる前に揃っていてほしいもの。
    private func warmupGates() -> [WarmupScheduler.Gate] {
        var gates = [WarmupScheduler.Gate("materialPrograms") { MaterialPrograms.isReadyForWarmup }]
        if FXPrograms.prewarmsOnThisDevice {
            // スキル演出の加算・模様の Program を待ち、出来たら幕の前に材質を作り切る（作れなければ従来の材質で代える）
            gates.append(WarmupScheduler.Gate("fxPrograms") { [weak self] in
                FXPrograms.isSettled && (self?.world?.skillDirector.player.prewarmShaded() ?? true)
            })
        }
        #if !targetEnvironment(simulator)
        // シミュレータでは renderCallbacks.postProcess が呼ばれないため待たない
        let post = post
        gates.append(WarmupScheduler.Gate("postProcess") { post.isReady })
        #endif
        return gates
    }

    // MARK: ループ

    /// いま描画ループに指定するフレームレート（一時停止中は 30 に落として発熱・電池を抑える）。
    private var currentFrameRate: Int {
        let fps = governed.settings.frameRate
        return wasPaused ? min(30, fps) : fps
    }

    private func onUpdate(deltaTime rawDelta: Double) {
        guard let view else { return }
        updateCount += 1
        // 後処理はウィンドウへ載って描画が回り始めてから（最初のフレームを描いた後に）取り付ける
        // （描画系の準備前に renderCallbacks を触ると落ちる）
        if !postAttached, updateCount >= 2, view.arView.window != nil {
            postAttached = true
            if PostProcessor.isAvailable { post.attach(to: view.arView) }
            nativeScale = view.arView.contentScaleFactor
            applyRenderScale()
        }
        guard let world else {
            // 地面テクスチャの生成待ち（所要は端末・画質で 0.2〜1 秒程度）。時間で 0 → 15% へ近づける
            let t = CACurrentMediaTime() - loadStart
            view.setLoading(progress: 0.15 * (1 - exp(-t / 0.6)), label: L("地形を生成中", "Generating terrain"))
            return
        }
        // 30fps 設定: 描画ループが指定より速く回る環境（シミュレータ等）でも更新は 30Hz に間引く
        var deltaTime = rawDelta
        let fps = currentFrameRate
        if fps < 60 {
            paceAccumulator += rawDelta
            let interval = 1.0 / Double(fps)
            guard paceAccumulator >= interval * 0.9 else { return }
            deltaTime = paceAccumulator
            paceAccumulator = 0
        }
        #if DEBUG
        // 比較撮影（FXCapture）が撮り終えて再開した最初のフレームは、撮る間の待ち時間を流さない（sim は 0.25 秒・演出は 0.1 秒で
        // 丸めるので、撮るたびに sim だけが先へ進み、演出が撮影の時刻より遅れていた。奥義の崩落で約 0.4 秒）
        if fxCapture?.takeResumed() == true { deltaTime = min(deltaTime, 1.0 / 60) }
        // 比較撮影の 1 tick 送り（-fxCaptureLockstep）: 描くたびに sim を 1 tick、描画・演出・モーションの時刻も同じ 1 tick だけ進める
        // （遅いシミュレータでも sim の時刻と画の時刻がずれない。撮影の時刻 = sim の時刻 = モーションの時刻）
        if let capture = fxCapture, capture.lockstep, !capture.isFrozen { deltaTime = Balance.dt }
        #endif
        let dt = min(max(deltaTime, 0), 0.1)
        defer {
            publishCameraViewport(dt: dt)
            // ヒットストップの間は Effekseer の時間も止める（BattleFeel）
            var held = feel.isHolding(now: CACurrentMediaTime())
            #if DEBUG
            // 比較撮影（FXCapture）が止めている間は Effekseer も止める（撮る時刻の効果を写す）
            if fxCapture?.isFrozen == true { held = true }
            #endif
            drawEffekseer(dt: controller.isPaused || scheduler != nil || held ? 0 : dt)
        }
        if let scheduler {
            warmupFrame(world: world, view: view, scheduler: scheduler, frameDt: deltaTime, dt: dt)
            return
        }
        // シーク・再同期の後は前の時刻の演出を捨てて今の状態で描き直す（一時停止中・シーク直後でも 1 回同期する）
        syncPresentationEpoch(world: world)
        if controller.seekingToTick != nil {
            // シーク中は sim が途中の tick を行き来するので同期せず、直前の画のままカメラだけ動かす
            pendingEvents.removeAll(keepingCapacity: true)
            updateCamera(world: world, dt: Float(dt))
            return
        }
        #if DEBUG
        // 比較撮影（FXCapture）が画面を撮る間は、sim・描画の同期・演出の時刻を止めたまま合図だけ待つ（一時停止の画面は出さない）
        if let capture = fxCapture, capture.isFrozen {
            capture.tick(controller: controller, world: world, arView: view.arView, quality: governed.settings.quality)
            return
        }
        #endif
        if controller.isPaused {
            // 一時停止中はシミュレーション・同期を止め、カメラ（自由視点）だけ動かす
            if !wasPaused {
                view.combatText.clear()
                wasPaused = true
                applyFrameRate()
            }
            if controller.state.tick != syncedTick {
                // 一時停止中のコマ送り（stepTicks）: 進めた分を描く（戦闘数値はその位置で止まって見える）。
                // 大きく進んだ時（UI テストの早送りなど）は演出を出さずに状態だけ合わせる
                let small = PresentationEpochs.showsFrameStepEvents(from: syncedTick, to: controller.state.tick)
                syncedTick = controller.state.tick
                world.sync(events: small ? pendingEvents : [], dt: Float(dt), rig: rig)
                if small { world.updateOverlay(dt: 0, rig: rig) }
            }
            pendingEvents.removeAll(keepingCapacity: true)
            updateCamera(world: world, dt: Float(dt))
            return
        }
        if wasPaused {
            wasPaused = false
            applyFrameRate()
            // 一時停止の前後のフレームは自動調整の判定に使わない
            governor.resetWindow()
        }
        #if DEBUG || SCREENSHOTS
        debugAutoDrive(dt: dt)
        #endif
        #if DEBUG
        debugCoreFinaleDemo()
        #endif
        let t0 = CACurrentMediaTime()
        controller.frame(dt: deltaTime)
        let t1 = CACurrentMediaTime()
        let probe = PerfProbe.shared
        if probe.enabled { probe.stop(.sim, t0) }
        // オンラインの再同期は frame の中で起きる（置き換え後に進めた分のイベントは receive が残している）
        syncPresentationEpoch(world: world)
        syncedTick = controller.state.tick
        // 手応え（BattleFeel）: 自分が関わる重い命中で描画の時間だけ止める（位置・カメラ・sim は進める）。
        // 自分が関わる奥義で画面の脈（後処理）とカメラの押し込み
        let feelFrame = feel.frame(events: pendingEvents, controller: controller, now: CACurrentMediaTime(),
                                   enabled: feelEnabled)
        if let p = feelFrame.pulse { post.pulse(p) }
        if let push = feelFrame.pushIn { rig.addPushIn(push) }
        let presentDt = feelFrame.hold ? 0 : dt
        world.sync(events: pendingEvents, dt: Float(presentDt), rig: rig)
        pendingEvents.removeAll(keepingCapacity: true)
        #if DEBUG
        fxCapture?.tick(controller: controller, world: world, arView: view.arView, quality: governed.settings.quality)
        #endif
        #if DEBUG || TESTER_TOOLS
        fxCheck?.tick(controller: controller)
        #endif
        let tc = probe.start()
        updateCamera(world: world, dt: Float(dt))
        probe.stop(.camera, tc)
        let t2 = CACurrentMediaTime()
        world.updateOverlay(dt: Float(presentDt), rig: rig)
        updateRipples(world: world)
        let t3 = CACurrentMediaTime()
        if probe.enabled { probe.stop(.overlay, t2) }
        frameStats.record(frameDt: deltaTime, sim: t1 - t0, sync: t2 - t1, overlay: t3 - t2)
        if let change = governor.record(frameDt: deltaTime, work: t3 - t0) { applyGovernor(change) }
        if probe.enabled {
            probe.stop(.governor, t3)
            probe.endFrame(frameDt: deltaTime, target: frameStats.targetInterval, entities: world.liveEntityCount,
                           quality: "Q\(governor.step)")
            view.perfLabel?.update(probe.liveText)
        }
        #if DEBUG
        view.debugOverlay.record(frameDt: deltaTime, sim: t1 - t0, sync: t3 - t1, entities: world.liveEntityCount)
        view.debugOverlay.detail = "Q \(governor.step)"
        #endif
        #if DEBUG || SCREENSHOTS
        if let perfRun, perfRun.tick(dt: deltaTime, entities: world.liveEntityCount) { finishPerfRun(perfRun) }
        #endif
    }

    // MARK: 不連続（シーク・再同期）
    //
    // 観戦のシーク・オンラインの再同期（controller.presentationEpoch の変化）では、前の時刻の演出とイベントを捨てて今の状態で
    // 描き直す（一時停止中でも 1 回同期する）。シーク中は同期せず直前の画を保つ。一時停止中のコマ送りは進めた分を描く。

    /// presentationEpoch の追跡（判断だけの値型。単体テスト対象）。
    /// - 描画に反映した値（読み込み中に変わっていたら、幕が上がった最初のフレームで作り直す）
    /// - 溜めているイベントの値（不連続より前に溜まったイベントを捨てる。オンラインの再同期は frame の中で
    ///   「置き換え → 届いた分を進める」の順に起きるので、置き換え後のイベントは残す）
    struct PresentationEpochs: Equatable {
        /// 一時停止中に進んだ tick がこれ以下なら（コマ送り）演出も描く。大きく進んだ時（UI テストの早送りなど）は状態だけ合わせる。
        static let frameStepEventLimit = 30

        private(set) var presented: Int
        private(set) var events: Int

        init(epoch: Int) {
            presented = epoch
            events = epoch
        }

        /// sim のイベントが届いた。true = 溜めている分は前の時刻のものなので捨てる（不連続の後に届いた最初のイベント）。
        mutating func noteEvents(epoch: Int) -> Bool {
            guard epoch != events else { return false }
            events = epoch
            return true
        }

        /// 描画の前。reset = 作り直す、dropPending = 溜めている分を捨てる（置き換えの後のイベントがまだ届いていない）。
        mutating func beginFrame(epoch: Int) -> (reset: Bool, dropPending: Bool) {
            guard epoch != presented else { return (false, false) }
            presented = epoch
            guard epoch != events else { return (true, false) }
            events = epoch
            return (true, true)
        }

        /// 一時停止中に from → to まで進んだ（コマ送り）分の演出を描くか。
        static func showsFrameStepEvents(from: Int, to: Int) -> Bool {
            abs(to - from) <= frameStepEventLimit
        }
    }

    /// sim のイベントを次の同期まで溜める（不連続より前に溜まった分は捨てる）。
    private func receive(_ events: [SimEvent]) {
        if epochs.noteEvents(epoch: controller.presentationEpoch) {
            pendingEvents.removeAll(keepingCapacity: true)
            finaleTriggered = false
        }
        pendingEvents.append(contentsOf: events)
        if events.contains(where: CoreFinale.isTrigger) { finaleTriggered = true }
    }

    /// presentationEpoch が変わっていたら描画を今の状態で作り直す（シークの完了・オンラインの再同期。一時停止中も）。
    private func syncPresentationEpoch(world: BattleWorld) {
        let change = epochs.beginFrame(epoch: controller.presentationEpoch)
        guard change.reset else { return }
        if change.dropPending {
            pendingEvents.removeAll(keepingCapacity: true)
            finaleTriggered = false
        }
        // 終幕は作り直す（終わっていない時刻へ戻ればゲームカメラ、終わった時刻なら引きの構図。この後の updateCamera で決める）
        endFinale()
        world.resetForPresentationEpoch(rig: rig)
        syncedTick = controller.state.tick
        followSun()
    }

    // MARK: Star Core の終幕

    /// ゲームカメラ → 終幕のカメラ（Core の破壊で終わった後）→ 影の追従。
    private func updateCamera(world: BattleWorld, dt: Float) {
        world.updateCamera(rig: rig, dt: dt, snap: false)
        updateFinaleCamera(world: world)
        if rig.isFirstPerson && !rig.isPresenting {
            finaleSky?.isShown = true
            finaleSky?.follow(rig.camera.position)
        } else if !rig.isPresenting {
            finaleSky?.isShown = false
        }
        followSun()
    }

    /// 終幕の姿勢をゲームカメラの上に重ねる（時刻は倒壊の演出と同じ BattleWorld.presentationTime − Core の deathTime）。
    /// 終幕を始めた後に終わっていない状態へ戻った（巻き戻し）ら外す。リザルトの後に観戦者がカメラを動かしたら（戦術マップ・
    /// 追従先の選択）ゲームカメラへ返す。
    private func updateFinaleCamera(world: BattleWorld) {
        guard let end = CoreFinale.destroyedCore(in: controller.state) else {
            finaleTriggered = false
            if finale != nil { endFinale() }
            return
        }
        if finale?.team != end.team || finale?.deathTime != end.deathTime {
            // 決着の時刻のヒーローの位置（sim は止まっている）も見て、手前のヒーローで結晶が隠れにくい向きにする
            let s = controller.state
            let heroes = s.units.compactMap { u -> SIMD2<Float>? in
                guard u.kind == .hero, u.isAlive, u.hero?.isDead != true else { return nil }
                let p = worldPosition(u.pos)
                return SIMD2(p.x, p.z)
            }
            let shot = CoreFinaleShot(team: end.team, map: controller.ctx.map, candidates: finaleCandidates[end.team],
                                      heroes: heroes, reducedMotion: UIAccessibility.isReduceMotionEnabled, aspect: viewAspect)
            finale = CoreFinaleRun(team: end.team, shot: shot, deathTime: end.deathTime, skipped: !finaleTriggered,
                                   cameraMode: controller.cameraMode)
            finaleTriggered = false
        }
        guard var run = finale, !run.released else { return }
        let t = run.elapsed(presentationTime: world.presentationTime)
        if t >= TowerTimeline.finaleResult, controller.cameraMode != run.cameraMode {
            run.released = true
            finale = run
            finaleShadow = nil
            OverheadBar.cinematicHidden = false
            finaleSky?.isShown = false
            return
        }
        let pose = run.shot.pose(at: t, game: rig.gamePose)
        rig.present(pose)
        finaleShadow = run.shot.shadowFrame(for: pose)
        let cinematic = run.shot.hidesOverheadBars(at: t)
        OverheadBar.cinematicHidden = cinematic
        finaleSky?.isShown = cinematic
        if cinematic { finaleSky?.follow(pose.position) }
    }

    /// 終幕をやめてゲームカメラへ戻す（次の updateCamera で向きも戻る）。
    private func endFinale() {
        finale = nil
        finaleShadow = nil
        OverheadBar.cinematicHidden = false
        finaleSky?.isShown = false
    }

    /// 前のフレームに後処理へ渡した歪みの輪の数（輪が無くなったフレームに一度だけ空を渡す）。
    private var rippleCount = 0

    /// スキル演出の輪の画面の歪み（FXMesh.refract）: 輪の中心と半径を画面へ投影して後処理へ渡す。後処理が無い環境では何もしない。
    /// 地面の輪は横（カメラの右）と奥（地面の上の前）の半径を別に投影して楕円にする。
    private func updateRipples(world: BattleWorld) {
        guard PostProcessor.isAvailable, let arView = view?.arView else { return }
        let list = world.skillDirector.player.refractions()
        guard !list.isEmpty || rippleCount > 0 else { return }
        rippleCount = list.count
        let size = arView.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let camera = rig.camera
        let projection = CombatTextProjection(position: camera.position, orientation: camera.orientation,
                                              viewport: size, verticalFOV: rig.verticalFOV,
                                              near: camera.camera.near, far: camera.camera.far)
        let right = camera.orientation.act(SIMD3<Float>(1, 0, 0))
        var flat = camera.orientation.act(SIMD3<Float>(0, 0, -1))
        flat.y = 0
        let ahead = simd_length(flat) > 1e-4 ? simd_normalize(flat) : SIMD3<Float>(0, 0, -1)
        let w = Float(size.width), h = Float(size.height)
        var out: [PostProcessor.Ripple] = []
        out.reserveCapacity(list.count)
        for r in list {
            guard let c = projection.project(r.center), let ex = projection.project(r.center + right * r.radius),
                  let ey = projection.project(r.center + ahead * r.radius) else { continue }
            let center = SIMD2<Float>(Float(c.x) / w, Float(c.y) / h)
            let radius = SIMD2<Float>(max(0.002, abs(Float(ex.x - c.x)) / w), max(0.002, abs(Float(ey.y - c.y)) / h))
            out.append(PostProcessor.Ripple(center: center, radius: radius, strength: r.strength))
        }
        post.ripples(out)
    }

    /// 描画中の画面の縦横比。
    private var viewAspect: Float {
        guard let size = view?.arView.bounds.size, size.width > 0, size.height > 0 else { return CameraRig.designAspect }
        return Float(size.width / size.height)
    }

    /// 幕の裏の 1 フレーム。描画同期（初回はヒーロー・構造物の生成）→ 準備の段 → 影の両状態 → 落ち着き待ち。
    private func warmupFrame(world: BattleWorld, view: BattleRenderView, scheduler: WarmupScheduler, frameDt: Double,
                             dt: Double) {
        warmupFrameIndex += 1
        let t0 = CACurrentMediaTime()
        world.sync(events: [], dt: Float(dt), rig: rig)
        world.updateCamera(rig: rig, dt: 0, snap: true, warmup: true)
        followSun()
        // 終幕の空も幕の裏で描いておく（シェーダーの用意。カメラの位置に置くので画面の隅に映るだけ）
        finaleSky?.isShown = true
        finaleSky?.follow(rig.camera.position)
        // 最初のフレームは同期そのもの（ヒーロー・構造物の初回生成）が重いので、準備の段は次のフレームから
        guard warmupFrameIndex > 1 else {
            let now = CACurrentMediaTime()
            note(String(format: "first warm-up frame: initial sync %.0f ms (+%.0f ms after world build start)",
                        (now - t0) * 1000, (now - buildStart) * 1000))
            return
        }
        if warmupFrameIndex == 2 {
            note(String(format: "warm-up scheduler starts +%.0f ms after world build start", (t0 - buildStart) * 1000))
        }
        #if DEBUG || SCREENSHOTS
        if warmupFrameIndex <= 24 {
            note(String(format: "warm-up frame %d start +%.0f ms (dt %.1f ms)", warmupFrameIndex, (t0 - buildStart) * 1000,
                        frameDt * 1000))
        }
        #endif
        let d = scheduler.frame(dt: frameDt)
        setSunShadow(governed.settings.quality.shadows != d.invertShadows)
        let label: String
        switch scheduler.phase {
        case .steps: label = L("戦場を構築中", "Building battlefield")
        case .shadowVariants, .settle: label = L("描画を最適化中", "Optimizing rendering")
        case .done: label = L("準備完了", "Ready")
        }
        view.setLoading(progress: 0.15 + 0.85 * scheduler.displayProgress(), label: label)
        if d.finished { completeWarmup(world: world, view: view, scheduler: scheduler) }
    }

    private func completeWarmup(world: BattleWorld, view: BattleRenderView, scheduler: WarmupScheduler) {
        self.scheduler = nil
        for n in scheduler.notes { note(n) }
        if let ms = MaterialPrograms.buildMs { note(String(format: "material programs built in %.0f ms", ms)) }
        if let ms = PostProcessShaderCache.compileMs { note(String(format: "post-process pipelines compiled in %.0f ms", ms)) }
        if let ms = FXPrograms.buildMs { note(String(format: "fx programs built in %.0f ms", ms)) }
        // 演出の加算・模様の材質が幕に間に合わなければ、この試合は従来の材質で出す（プレイ中に作らない）
        if !world.skillDirector.player.sealShadedMaterials() { note("fx shaded materials not ready at curtain: legacy materials") }
        world.finishWarmup()
        finaleSky?.isShown = false
        setSunShadow(governed.settings.quality.shadows)
        // 影の両状態を描き終えたので、自動調整が影を切り替えてよい
        if let change = governor.setShadowSwitchable(scheduler.shadowVariantsWarmed) { applyGovernor(change) }
        // 幕が透け始める前に、ウォームアップ用の俯瞰から実際の目線へ戻す。
        world.updateCamera(rig: rig, dt: 0, snap: true)
        followSun()
        view.setLoading(progress: 1, label: L("準備完了", "Ready"))
        view.liftCurtain()
        // ここから試合開始（予備駆動は sim を進めずに待っている。HUD もここで表示する）
        controller.markPresentationReady()
        beginLive()
    }

    // MARK: 計測

    /// 幕が上がった（ここから先の生成・ヒッチはプレイ中のものとして数える）。
    private func beginLive() {
        guard !liveStarted else { return }
        liveStarted = true
        AssetLedger.beginLive()
        frameStats.reset()
        frameStats.setFrameRate(governed.settings.frameRate)
        frameStats.beginLive()
        PerfProbe.shared.begin(context: "\(settings.quality)")
        view?.perfLabel?.isHidden = !PerfProbe.shared.enabled
        view?.setNeedsLayout()
        governor.resetWindow()
        if DebugLaunch.args.contains("-visualReview") { note("visual review: frame-time adaptation disabled; thermal limits retained") }
        note("quality at live: \(governor.step) (thermal \(AdaptiveQuality.thermalName(governor.thermal)), low power \(governor.lowPower))")
        if let loadInterval { FrameStats.signposter.endInterval("battle.load", loadInterval) }
        loadInterval = nil
        #if DEBUG || SCREENSHOTS
        if let seconds = PerfRun.requestedSeconds {
            perfRun = PerfRun(seconds: seconds)
            controller.speed = PerfRun.requestedSpeed
        }
        liveAt = CACurrentMediaTime()
        #endif
    }

    #if DEBUG || SCREENSHOTS
    private var liveAt: Double = 0

    private func finishPerfRun(_ run: PerfRun) {
        let loadMs = (liveAt - loadStart) * 1000
        let warmupMs = (liveAt - buildStart) * 1000
        let frames = warmupFrameIndex
        let settings = governed.settings
        let speed = controller.speed
        note(String(format: "quality at end: %@ (frame p95 %.1f ms, work p95 %.2f ms over the last window)",
                    governor.step.description, governor.lastFrameP95Ms, governor.lastWorkP95Ms))
        let notes = notes
        let skillFXBudget = world?.skillDirector.player.budgetSnapshot()
        run.finish { thermal, footprint, entities in
            PerfReport(device: PerfRun.deviceModel, os: UIDevice.current.systemVersion, build: PerfRun.buildName,
                       quality: "\(settings.quality.level)", frameRate: settings.frameRate, speed: speed,
                       requestedSeconds: run.seconds, loadMs: loadMs, warmupMs: warmupMs, warmupFrames: frames,
                       frame: frameStats.summary(), ledger: AssetLedger.snapshot(), thermalStates: thermal,
                       peakFootprintMB: footprint, peakEntities: entities, notes: notes, syncWork: world?.workStats.summary,
                       skillFXBudget: skillFXBudget)
        }
    }
    #endif

    /// 計測ログに 1 行残す（上限付き）。
    private func note(_ text: String) {
        guard notes.count < BattleRenderer.maxNotes else { return }
        notes.append(text)
    }

    // MARK: 設定

    /// Effekseer の効果を進めて描く（一時停止・準備中は進めない）。
    private func drawEffekseer(dt: Double) {
        guard let view, let fx = view.effekseer else { return }
        var dt = dt
        #if DEBUG
        if let world, dt > 0 { dt = debugEffekseerDemo(fx, world: world, dt: dt) }
        #endif
        // 後処理の中で描けるなら進めるだけ（描くのは描画スレッドの後処理）。描けない間は重ね描き
        let inPost = post.drawsEffekseer(now: CACurrentMediaTime())
        // 後処理の中で描く経路の安全装置の結果（確かめで光らなければその試合は重ね描き）を計測ログへ
        for r in post.effekseerPass.takeReports() {
            note(r)
            #if DEBUG
            NSLog("%@", "[Effekseer] \(r)")
            #endif
        }
        if let world {
            world.workStats.measure(.effekseer, live: controller.isPresentationReady && !controller.isPaused) {
                fx.render(camera: rig.camera, host: view, dt: dt, inPostProcess: inPost)
            }
        } else {
            fx.render(camera: rig.camera, host: view, dt: dt, inPostProcess: inPost)
        }
    }

    /// 戦闘の手応え（ヒットストップ・奥義の画面の脈・カメラの押し込み）。描画だけ。
    private let feel = BattleFeel()

    /// 手応えを出す場面か（観戦・リプレイ・シーク・一時停止では出さない。比較撮影は時刻を揃えるため出さない）。
    private var feelEnabled: Bool {
        guard !controller.isSpectating, controller.seekingToTick == nil, !controller.isPaused else { return false }
        #if DEBUG
        if fxCapture != nil { return false }
        #endif
        return true
    }

    #if DEBUG || TESTER_TOOLS
    /// 内部ビルドの演出チェック（設定 > テスター用。FXCheckSession が始めた試合だけ）。
    private lazy var fxCheck: FXCheckDriver? = FXCheckSession.shared.driver(for: controller)
    #endif
    #if DEBUG
    /// -fxCapture: スキル演出の比較撮影（FXCapture）。
    private lazy var fxCapture: FXCapture? = FXCapture.isRequested ? FXCapture() : nil
    #endif
    #if DEBUG || SCREENSHOTS
    private var autoClock: Double = 0
    private var autoStep = 0
    /// -efkAuto <atk|s1|s2|ult|quality>: Release 計測でも通常の入力で人形へ接近・攻撃する。
    private func debugAutoDrive(dt: Double) {
        guard let what = DebugLaunch.value(after: "-efkAuto"), let me = controller.humanIndex else { return }
        let s = controller.state
        autoClock += dt
        guard autoClock >= 0.5 else { return }
        autoClock = 0
        autoStep += 1
        guard autoStep > 8 else { return }
        let u = s.units[me]
        let foes = s.units.filter { $0.isAlive && $0.team != u.team && ($0.kind == .dummy || $0.kind == .hero) }
        guard let foe = foes.min(by: { $0.pos.distance(to: u.pos) < $1.pos.distance(to: u.pos) }) else { return }
        let dist = foe.pos.distance(to: u.pos)
        let reach: Double = what == "atk" ? 420 : 380
        if dist > reach + 120 { controller.send(.moveTo(point: foe.pos)); return }
        if dist < reach - 40, what != "atk" { controller.send(.move(direction: Vec2(0, 0))) }
        guard autoStep % 4 == 0 else { return }
        switch what {
        case "s1": controller.send(.castSkill(slot: .skill1, target: .unit(foe.id)))
        case "s2": controller.send(.castSkill(slot: .skill2, target: .unit(foe.id)))
        case "ult": controller.send(.castSkill(slot: .ultimate, target: .unit(foe.id)))
        case "quality":
            // Reproducible H025 practice/perf sequence using real simulation inputs.
            switch (autoStep / 4) % 5 {
            case 1: controller.send(.castSkill(slot: .skill1, target: .unit(foe.id)))
            case 2: controller.send(.castSkill(slot: .skill2, target: .unit(foe.id)))
            case 3: controller.send(.castSkill(slot: .ultimate, target: .unit(foe.id)))
            case 4: controller.send(.move(direction: Vec2(0.5, 0.5)))
            default: controller.send(.attack(targetID: foe.id))
            }
        default: controller.send(.attack(targetID: foe.id))
        }
    }
    #endif

    #if DEBUG
    private var finaleDemoDone = false
    /// -coreFinaleDemo <red|blue>: 幕が上がって 2 秒後、その Core を守る塔を倒した状態に置き換え（controller.restore。sim の
    /// 規則は変えない）、攻める側のヒーローを Core の前へ、守る側を地図の中央へ移して Core の HP を僅かにする。
    /// 数秒で Core が sim の規則どおりに壊れ、終幕が流れる（撮影用。-battle spectate / standard -botControl と併せる）。
    private func debugCoreFinaleDemo() {
        guard !finaleDemoDone, let raw = DebugLaunch.value(after: "-coreFinaleDemo"), !controller.isEnded,
              controller.isPresentationReady, CACurrentMediaTime() - liveAt > 2 else { return }
        finaleDemoDone = true
        let team: Team = raw == "blue" ? .blue : .red
        let map = controller.ctx.map
        let core = map.core(team)
        let inward = (Balance.mapCenter - core).normalized
        var s = controller.state
        var attacker = 0, defender = 0
        for i in s.units.indices {
            let u = s.units[i]
            switch u.kind {
            case .tower where u.team == team:
                s.units[i].isAlive = false
                s.units[i].hp = 0
                s.units[i].deathTime = s.time
            case .core where u.team == team:
                s.units[i].hp = min(u.hp, u.stats.maxHP * 0.03)
            case .hero where u.team == team.opponent:
                let a = (Double(attacker) - 2) * 0.32
                let dir = Vec2(inward.x * cos(a) - inward.y * sin(a), inward.x * sin(a) + inward.y * cos(a))
                place(&s.units[i], at: core + dir * 520)
                s.units[i].attackTargetID = s.units.first { $0.kind == .core && $0.team == team }?.id
                attacker += 1
            case .hero where u.team == team:
                place(&s.units[i], at: Balance.mapCenter + Vec2(Double(defender) * 150, 0))
                defender += 1
            default:
                break
            }
        }
        controller.restore(s)

        func place(_ u: inout VelstriaCore.Unit, at p: Vec2) {
            u.pos = p
            u.prevPos = p
            u.path.removeAll()
            u.moveIntent = .none
            u.hp = u.stats.maxHP
        }
    }

    private var efkDemo = EffekseerDemo()
    /// 起動引数 -efkDemo <効果名> [-efkFrames 60] [-efkStep 4] [-efkYaw 度] [-efkAhead m]
    /// 自分のヒーローの位置（ahead だけ前）で再生して止め、/tmp/efk-advance が置かれるたびに step フレーム進める
    /// （コマ撮りで各フェーズを確認する用。frames を過ぎたら最初から）。戻り値は効果へ進める秒数。
    private func debugEffekseerDemo(_ fx: EffekseerOverlay, world: BattleWorld, dt: Double) -> Double {
        guard let name = DebugLaunch.value(after: "-efkDemo") else { return dt }
        func number(_ flag: String, _ d: Double) -> Double { DebugLaunch.value(after: flag).flatMap(Double.init) ?? d }
        guard let id = controller.humanHeroID, let p = world.units.worldPositionOf(id) else { return 0 }
        return efkDemo.advance(dt: dt, fx: fx, names: name, at: p,
                               yaw: Float(number("-efkYaw", 0) * .pi / 180), ahead: Float(number("-efkAhead", 0)),
                               frames: number("-efkFrames", 60), step: number("-efkStep", 4))
    }
    #endif

    private func publishCameraViewport(dt: Double) {
        guard let size = view?.arView.bounds.size, size.width > 0, size.height > 0 else { return }
        controller.updateCameraViewport(rig.groundFootprint(aspectRatio: Float(size.width / size.height)), dt: dt)
    }

    func apply(settings new: RenderSettings) {
        let new = BattleRenderer.effectiveUserSettings(new)
        guard new != settings else { return }
        settings = new
        if let change = governor.setUser(new) {
            applyGovernor(change)
        } else if governor.output != governed {
            applyGoverned(governor.output)
        }
    }

    private func updateThermalState() {
        if let change = governor.setThermal(ProcessInfo.processInfo.thermalState) { applyGovernor(change) }
    }

    private func updatePowerState() {
        if let change = governor.setLowPower(ProcessInfo.processInfo.isLowPowerModeEnabled) { applyGovernor(change) }
    }

    /// 画質の自動調整の決定を反映し、signpost と計測ログに残す。
    private func applyGovernor(_ change: AdaptiveQuality.Change) {
        applyGoverned(change.output)
        let text = change.summary
        FrameStats.signposter.emitEvent("quality", "\(text, privacy: .public)")
        note("quality " + text)
    }

    private func applyGoverned(_ new: AdaptiveQuality.Output) {
        let old = governed
        governed = new
        if new.settings.frameRate != old.settings.frameRate { applyFrameRate() }
        // ウォームアップ中の影は WarmupScheduler の指示で毎フレーム決める
        if new.settings.quality.shadows != old.settings.quality.shadows, scheduler == nil { applyShadows() }
        if new.post != old.post { post.apply(BattleRenderer.availablePost(new.post)) }
        if new.renderScale != old.renderScale { applyRenderScale() }
        if new.settings != old.settings { world?.apply(settings: new.settings) }
    }

    /// 後処理が使えない環境（シミュレータ）では常に low（後処理なし）。
    private static func availablePost(_ p: PostProcessSettings) -> PostProcessSettings {
        PostProcessor.isAvailable ? p : .preset(.low)
    }

    private func applyFrameRate() {
        guard let arView = view?.arView else { return }
        let fps = currentFrameRate
        frameStats.setFrameRate(governed.settings.frameRate)
        guard appliedFrameRate != fps else { return }
        appliedFrameRate = fps
        // ARView は公開の preferredFramesPerSecond を持たないため、RealityKit のフレームレート指定を使う
        arView.__enableAutomaticFrameRate = false
        arView.__preferredFrameRate = Float(fps)
    }

    /// 描画解像度（Apple の推奨どおり contentScaleFactor を下げる）。ウィンドウへ載る前は端末の倍率が分からないので待つ。
    private func applyRenderScale() {
        guard let arView = view?.arView, nativeScale > 0, appliedScale != governed.renderScale else { return }
        appliedScale = governed.renderScale
        arView.contentScaleFactor = nativeScale * CGFloat(governed.renderScale)
    }

    // MARK: 破棄

    func teardown() {
        controller.updateCameraViewport([], dt: 1)
        frameStats.endLive()
        PerfProbe.shared.end()
        AssetLedger.end()
        if let loadInterval { FrameStats.signposter.endInterval("battle.load", loadInterval) }
        loadInterval = nil
        loadTask?.cancel()
        loadTask = nil
        StagePrep.discard()
        updateSubscription?.cancel()
        updateSubscription = nil
        if let token = eventToken {
            controller.unsubscribe(token)
            eventToken = nil
        }
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
            self.thermalObserver = nil
        }
        if let powerObserver {
            NotificationCenter.default.removeObserver(powerObserver)
            self.powerObserver = nil
        }
        scheduler = nil
        pendingEvents.removeAll()
        endFinale()
        world?.teardown()
        world = nil
        anchor.removeFromParent()
        post.attachEffekseer(nil)
        post.detach()
        if let arView = view?.arView {
            arView.scene.anchors.removeAll()
        }
        view?.combatText.clear()
        view = nil
    }
}
