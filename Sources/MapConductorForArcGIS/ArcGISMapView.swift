import ArcGIS
import Combine
import Foundation
@_spi(MapConductorDriver) import MapConductorCore
import SwiftUI

private typealias ArcGISStrategyController = StrategyMarkerController<
    Graphic,
    AnyMarkerRenderingStrategy<Graphic>,
    ArcGISMarkerRenderer
>

public struct ArcGISMapView: View {
    @ObservedObject private var state: ArcGISMapViewState
    private let cameraRestriction: CameraRestriction?
    private let handlers: MapViewHandlers<ArcGISMapViewState>
    private let style: MapViewStyle?
    private let onStyleDiagnostics: (([String]) -> Void)?
    private let content: () -> MapViewContent

    public init(
        state: ArcGISMapViewState,
        cameraRestriction: CameraRestriction? = nil,
        onMapLoaded: OnMapLoadedHandler<ArcGISMapViewState>? = nil,
        onMapClick: OnMapEventHandler? = nil,
        onMapLongClick: OnMapEventHandler? = nil,
        onCameraMoveStart: OnCameraMoveHandler? = nil,
        onCameraMove: OnCameraMoveHandler? = nil,
        onCameraMoveEnd: OnCameraMoveHandler? = nil,
        sdkInitialize: (() -> Void)? = nil,
        /// How the map looks, when the app states it rather than naming a
        /// design. `MapConductorVectorStyle` builds one; this backend cannot
        /// draw a vector style, so what it gets is raster tiles rendered
        /// from the same document.
        style: MapViewStyle? = nil,
        onStyleDiagnostics: (([String]) -> Void)? = nil,
        @MapViewContentBuilder content: @escaping () -> MapViewContent = { MapViewContent() }
    ) {
        self.state = state
        self.cameraRestriction = cameraRestriction
        self.style = style
        self.onStyleDiagnostics = onStyleDiagnostics
        self.handlers = MapViewHandlers(
            onMapLoaded: onMapLoaded,
            onMapClick: onMapClick,
            onMapLongClick: onMapLongClick,
            onCameraMoveStart: onCameraMoveStart,
            onCameraMove: onCameraMove,
            onCameraMoveEnd: onCameraMoveEnd,
            sdkInitialize: sdkInitialize
        )
        self.content = content
    }

    public var body: some View {
        // The provider's registry is in scope only while content is being assembled —
        // the same window in which Compose provides `LocalMapServiceRegistry` around the
        // content lambda. Bracketing the pass lets a removed plugin be noticed.
        let support = state.serviceRegistry.get(MarkerRenderingSupportKey.self)
        support?.beginContentPass()
        let mapContent = MapServiceRegistryScope.with(state.serviceRegistry) { content() }
        support?.endContentPass()
        return ArcGISMapViewBody(
            state: state,
            cameraRestriction: cameraRestriction,
            handlers: handlers,
            style: style,
            onStyleDiagnostics: onStyleDiagnostics,
            content: mapContent
        )
    }
}

private struct ArcGISMapViewBody: View {
    @ObservedObject var state: ArcGISMapViewState

    let cameraRestriction: CameraRestriction?
    let handlers: MapViewHandlers<ArcGISMapViewState>
    let style: MapViewStyle?
    let onStyleDiagnostics: (([String]) -> Void)?
    let content: MapViewContent

    @StateObject private var model: ArcGISMapViewModel

    init(
        state: ArcGISMapViewState,
        cameraRestriction: CameraRestriction? = nil,
        handlers: MapViewHandlers<ArcGISMapViewState>,
        style: MapViewStyle? = nil,
        onStyleDiagnostics: (([String]) -> Void)? = nil,
        content: MapViewContent
    ) {
        self.state = state
        self.cameraRestriction = cameraRestriction
        self.handlers = handlers
        self.style = style
        self.onStyleDiagnostics = onStyleDiagnostics
        self.content = content
        ArcGISSdkInitialization.runOnce(handlers.sdkInitialize)
        _model = StateObject(wrappedValue: ArcGISMapViewModel(state: state))
    }

    var body: some View {
        MapViewBase(
            attributionRules: state.mapDesignType.attributionRules,
            camera: state.cameraPosition,
            content: content
        ) {
            // An empty view, mounted only so there is an `updateUIView` to
            // keep the style in step. See `MapViewStyleApplier`.
            // The shared state may still hold the departing view's registry.
            // Install only after this view has registered its own controllers.
            if model.didBind {
                MapViewStyleApplier(host: model.styleHost, style: style, onDiagnostics: onStyleDiagnostics)
                    .frame(width: 0, height: 0)
            }
            SceneViewReader { proxy in
                SceneView(scene: model.container.scene, graphicsOverlays: model.container.graphicsOverlays)
                    .onSingleTapGesture { screenPoint, mapPoint in
                        Task {
                            _ = await model.controller?.handleTap(screenPoint: screenPoint, mapPoint: mapPoint)
                        }
                    }
                    .onLongPressGesture { screenPoint, mapPoint in
                        Task {
                            await model.controller?.handleLongPress(screenPoint: screenPoint, mapPoint: mapPoint)
                        }
                    }
                    .onDrawStatusChanged { status in
                        NSLog("[MapConductor][ArcGIS] drawStatus=%@", String(describing: status))
                    }
                    .onCameraChanged { camera in
                        model.notifyCameraMove(camera: camera)
                    }
                    .onViewpointChanged(kind: .centerAndScale) { _ in
                        model.updateInfoBubbleLayouts()
                    }
                    .onNavigatingChanged { _ in
                        model.updateInfoBubbleLayouts()
                    }
                    .onInteractingChanged { isInteracting in
                        if !isInteracting {
                            // The direct layers used to be rebuilt after every
                            // interaction, from when their callback could
                            // return nil and leave holes. It never does now,
                            // and every rebuild was a flicker: the new layer
                            // pyramid-loads from scratch and shows its
                            // transparent ancestors first. Rebuild only when
                            // the camera has landed on a level that was
                            // answered transparent.
                            if model.controller?.rasterLayerController.renderer.directLayersNeedRebuild() == true {
                                model.refreshDirectTileLayers()
                            }
                            model.handleDragInteractionEnded()
                        }
                    }
                    // マーカードラッグは「1秒長押し → ドラッグ」。ArcGIS の onLongPressGesture /
                    // onDragGesture は排他で長押し後にドラッグが発火しないため、単一の SwiftUI
                    // シーケンスジェスチャを使う（ArcGIS 専用モディファイアの後に置く必要がある）。
                    // highPriorityGesture なので 1 秒ホールド成立時のみ地図パンより優先される
                    // （通常の即時ドラッグはホールド不成立→地図パン、タップ→InfoBubble）。
                    .highPriorityGesture(
                        LongPressGesture(minimumDuration: 1.0)
                            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .local))
                            .onChanged { value in
                                if case let .second(true, drag?) = value {
                                    model.handleHoldDrag(location: drag.location, start: drag.startLocation)
                                }
                            }
                            .onEnded { _ in
                                model.handleHoldDragEnd()
                            }
                    )
                    .onAppear {
                        NSLog("[MapConductor][ArcGIS] SceneView onAppear begin")
                        model.attach(proxy: proxy)
                        NSLog("[MapConductor][ArcGIS] proxy attached")
                        model.bind(
                            state: state,
                            cameraRestriction: cameraRestriction,
                            onMapClick: handlers.onMapClick,
                            onMapLongClick: handlers.onMapLongClick,
                            onCameraMoveStart: handlers.onCameraMoveStart,
                            onCameraMove: handlers.onCameraMove,
                            onCameraMoveEnd: handlers.onCameraMoveEnd
                        )
                        NSLog("[MapConductor][ArcGIS] model bound")
                        model.controller?.notifyMapInitialized()
                        handlers.onMapLoaded?(state)
                        NSLog("[MapConductor][ArcGIS] SceneView onAppear end")
                    }
                    .onDisappear {
                        NSLog("[MapConductor][ArcGIS] SceneView onDisappear")
                        model.unbind(state: state)
                    }
                    .task(id: content.overlayIdentityFingerprint ^ model.strategyFingerprint) {
                        NSLog(
                            "[MapConductor][ArcGIS] content task fingerprint=%d markers=%d polylines=%d polygons=%d circles=%d groundImages=%d rasterLayers=%d infoBubbles=%d",
                            content.overlayIdentityFingerprint,
                            content.markers.count,
                            content.polylines.count,
                            content.polygons.count,
                            content.circles.count,
                            content.groundImages.count,
                            content.rasterLayers.count,
                            content.infoBubbles.count
                        )
                        await model.updateContent(content)
                    }
                    .task {
                        await model.observeSceneLoadStatus()
                    }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { model.updateViewportSize($0) }
            }

            InfoBubbleContainerRepresentable(
                container: model.infoBubbleContainer,
                bubbles: content.infoBubbles,
                sync: { [weak model] bubbles in model?.syncInfoBubbles(bubbles) }
            )
        } topContent: {
            if !state.uiSettings.scrollGesture {
                Color.clear
                    .contentShape(Rectangle())
                    .highPriorityGesture(DragGesture())
            }
        }
        .onAppear { warnUnsupportedSceneGestures(state.uiSettings) }
        .onChange(of: state.uiSettings) { _, ui in warnUnsupportedSceneGestures(ui) }
    }
}

/// 吹き出しを載せるコンテナ。``updateUIView`` で**毎回**吹き出しを同期する。
///
/// 地図側の `updateContent` は `.task(id: overlayIdentityFingerprint)` でしか走らず、指紋は
/// 吹き出しの id しか見ていない。中身や色だけが変わっても task は再実行されないので、
/// 以前は古い吹き出しが残った。ここは body が評価されるたびに呼ばれるので、中身の
/// 差し替えはここで拾う（`InfoBubbleOverlayCoordinator` は id ごとにホストを使い回し、
/// `rootView` を差し替えるだけなので、毎回呼んでも作り直しは起きない）。
private struct InfoBubbleContainerRepresentable: UIViewRepresentable {
    let container: PassthroughContainerView
    let bubbles: [InfoBubble]
    let sync: @MainActor ([InfoBubble]) -> Void

    func makeUIView(context: Context) -> PassthroughContainerView { container }
    func updateUIView(_ uiView: PassthroughContainerView, context: Context) {
        sync(bubbles)
    }
}

@MainActor
private enum ArcGISSdkInitialization {
    private static var didInitialize = false

    static func runOnce(_ sdkInitialize: (() -> Void)?) {
        guard let sdkInitialize else {
            NSLog("[MapConductor][ArcGIS] sdkInitialize is nil before scene creation")
            return
        }
        guard !didInitialize else {
            NSLog("[MapConductor][ArcGIS] sdkInitialize skipped before scene creation because it already ran")
            return
        }
        NSLog("[MapConductor][ArcGIS] sdkInitialize begin before scene creation")
        sdkInitialize()
        didInitialize = true
        NSLog("[MapConductor][ArcGIS] sdkInitialize end before scene creation")
    }
}

@MainActor
private final class ArcGISMapViewModel: ObservableObject, MarkerRenderingSupport {
    let container: ArcGISSceneContainer

    /// What the map offers the ``MapViewStyle`` installed on it.
    ///
    /// Held here rather than inherited: this provider draws with SwiftUI and
    /// its model is not a `MapViewCoordinatorBase`. The style comes off when
    /// the model does.
    let styleHost: MapViewStyleHost
    private let markerLayer = GraphicsOverlay()
    private let polylineLayer = GraphicsOverlay()
    private let polygonLayer = GraphicsOverlay()
    private let hullPolygonLayer = GraphicsOverlay()
    private let circleLayer = GraphicsOverlay()

    private(set) var controller: ArcGISMapViewController?
    private var hullPolygonController: ArcGISPolygonOverlayController?
    private var binder: MapViewBinder?
    @Published private(set) var didBind = false
    private let serviceRegistrations = MapServiceRegistrations()
    private var dragState: MarkerDragState = .idle
    /// 「1秒長押し → ドラッグ」ジェスチャでマーカーを掴んでいる間 true。
    private var holdDragActive = false

    private var cameraMoveEndWorkItem: DispatchWorkItem?
    private let cameraMoveEndDebounceSeconds = 0.18

    private var currentMarkerTileRasterLayer: RasterLayerState?
    /// 直近の content のラスターレイヤ。マーカーのタイル層だけが変わったときに合流し直すため。
    private var contentRasterLayers: [RasterLayerState] = []

    private var strategyMarkerController: ArcGISStrategyController?
    private var strategyMarkerRenderer: ArcGISMarkerRenderer?
    private var strategyMarkerSubscriptions: [String: AnyCancellable] = [:]
    private var strategyMarkerStatesById: [String: MarkerState] = [:]
    /// 接続中の strategy とそのマーカー。以前は `MapViewContent` の
    /// markerRenderingStrategy / markerRenderingMarkers を毎回読んでいたが、
    /// プラグインが ``MarkerRenderingSupport`` 経由で押し込む形に反転した。
    private(set) var connectedStrategyMarkers: [MarkerState] = []
    private(set) var hasConnectedStrategy = false
    private var strategyConnectedThisPass = false

    let infoBubbleContainer = PassthroughContainerView()
    private var infoBubbleCoordinator: InfoBubbleOverlayCoordinator?
    private var markerAnimationCoordinator: MarkerAnimationOverlayCoordinator?
    /// Whether the plain marker controller was last handed nothing because a
    /// strategy draws the markers (see the marker sink in `bind`).
    private var markersHandedToStrategy = false
    /// The design the scene was built with; a design set on the state before
    /// the controller existed is applied once it does.
    private var createdDesignId = ""
    private var retriedLoad = false

    init(state: ArcGISMapViewState) {
        styleHost = MapViewStyleHost(serviceRegistry: state.serviceRegistry)
        NSLog(
            "[MapConductor][ArcGIS] ArcGISMapViewModel init design=%@ camera=(lat=%f lon=%f zoom=%f bearing=%f tilt=%f)",
            String(describing: state.mapDesignType),
            state.cameraPosition.position.latitude,
            state.cameraPosition.position.longitude,
            state.cameraPosition.zoom,
            state.cameraPosition.bearing,
            state.cameraPosition.tilt
        )
        // The basemap is set on an empty scene rather than built into it, so
        // a scene whose basemap is out of reach is still a scene (a global
        // one is always WGS84) that can draw its own layers.
        let scene = ArcGIS.Scene()
        scene.basemap = ArcGISDesign.basemap(for: state.mapDesignType)
        createdDesignId = state.mapDesignType.getValue()
        let initialCamera = state.cameraPosition.toArcGISCamera()
        let initialCenter = state.cameraPosition.position.toArcGISPoint(spatialReference: .wgs84)
        let initialScale = max(1, state.cameraPosition.altitudeForArcGIS())
        scene.initialViewpoint = Viewpoint(
            center: initialCenter,
            scale: initialScale,
            camera: initialCamera
        )
        let surface = Surface()
        var elevationSources: [ElevationSource] = []
        for source in state.mapDesignType.elevationSources {
            if let url = URL(string: source) {
                let elevationSource = ArcGISTiledElevationSource(url: url)
                elevationSources.append(elevationSource)
                surface.addElevationSource(elevationSource)
            }
        }
        scene.baseSurface = surface

        markerLayer.renderingMode = .dynamic
        markerLayer.sceneProperties.surfacePlacement = .relative
        polylineLayer.sceneProperties.surfacePlacement = .drapedBillboarded
        polygonLayer.sceneProperties.surfacePlacement = .drapedBillboarded
        hullPolygonLayer.sceneProperties.surfacePlacement = .drapedBillboarded
        circleLayer.sceneProperties.surfacePlacement = .drapedFlat

        self.container = ArcGISSceneContainer(
            scene: scene,
            // 下から ポリゴン < サークル < ポリライン < マーカー（OverlayBand の順）。
            // 以前はサークルがポリゴンより下だった。
            graphicsOverlays: [polygonLayer, hullPolygonLayer, circleLayer, polylineLayer, markerLayer],
            cameraPosition: state.cameraPosition,
            baseSurface: surface,
            elevationSources: elevationSources
        )
        NSLog("[MapConductor][ArcGIS] ArcGISMapViewModel init complete overlays=%d", container.graphicsOverlays.count)
    }

    func attach(proxy: SceneViewProxy) {
        container.proxy = SceneViewProxyBox(proxy)
    }

    func updateViewportSize(_ size: CGSize) {
        container.viewportSize = size
        guard didBind, container.proxy != nil else { return }
        container.proxy?.proxy.setViewpointCamera(
            container.lastCameraPosition.toArcGISCamera(viewportSize: size, fieldOfView: container.verticalFieldOfView)
        )
    }

    func observeSceneLoadStatus() async {
        logSceneLoadStatus(container.scene.loadStatus)
        for await status in container.scene.$loadStatus {
            logSceneLoadStatus(status)
            // The basemap being taken away while it was being fetched (the
            // app went basemap-less, say for an offline raster) fails the
            // load; without one the scene needs no network, so it gets one
            // more go.
            if status == .failed, container.scene.basemap == nil, !retriedLoad {
                retriedLoad = true
                try? await container.scene.retryLoad()
            }
        }
    }

    private func logSceneLoadStatus(_ status: LoadStatus) {
        if status == .failed {
            NSLog(
                "[MapConductor][ArcGIS] scene loadStatus=%@ error=%@",
                String(describing: status),
                String(describing: container.scene.loadError)
            )
        } else {
            NSLog("[MapConductor][ArcGIS] scene loadStatus=%@", String(describing: status))
        }
    }


    /// ``MapViewCoordinatorBase/screenProjectionGate(feature:)`` と同じもの。
    /// ArcGIS のビューモデルは `MapViewCoordinatorBase` を継承していないので自前で持つ。
    static func screenProjectionGate(state: ArcGISMapViewState, feature: String) -> () -> Bool {
        let registry = state.serviceRegistry
        let provider = String(describing: type(of: state))
        return { ScreenProjectionRequirement.check(registry: registry, provider: provider, feature: feature) }
    }

    func bind(
        state: ArcGISMapViewState,
        cameraRestriction: CameraRestriction?,
        onMapClick: OnMapEventHandler?,
        onMapLongClick: OnMapEventHandler?,
        onCameraMoveStart: OnCameraMoveHandler?,
        onCameraMove: OnCameraMoveHandler?,
        onCameraMoveEnd: OnCameraMoveHandler?
    ) {
        if didBind {
            NSLog("[MapConductor][ArcGIS] bind skipped because model is already bound")
            return
        }
        // Publish marker rendering as a map-scoped capability. Add-on modules resolve it
        // from the registry; this provider never learns that clustering exists.
        serviceRegistrations.add(state.serviceRegistry.register(MarkerRenderingSupportKey.self, self))
        // この画面は 3D の SceneView で、**タイル 1 枚 = 256 デバイスピクセル**を
        // 前提にレベルを選ぶ。ポイントではなくピクセルなのがここの肝で、Retina では
        // 1 枚が画面で覆うのは 256pt ではなく `256 / scale` pt になる。
        //
        // レベルの選択は**宣言したサイズに依存しない**。実測（iPad Pro 11"、
        // scale=2、統一ズーム 12）では、256 と宣言しても 512 と宣言しても要求は
        // 同じ z=13 だった。z=13 のタイルが画面で覆うのは 128pt なので、256 と
        // 宣言すれば文字も線もちょうど半分、512 なら四分の一になる。同じ
        // 「江戸川区」のインクは 256 で 35x10、128 で 99x23、2D は 104x24。
        //
        // ここが 256 だったのは android の計測値をそのまま持ってきたためで、
        // iOS では測っていなかった。android の SceneView は dp 基準なので
        // あちらは 256 のままでよい（MapLibre と文字サイズが一致することを実測）。
        // 2D の `ArcGISMapView2D` は宣言どおり pt で扱うので、何も登録しない。
        // And no ladder changes it: the view picks its level by the ground a
        // tile covers and shows every tile across those 256 device pixels
        // whatever `tileWidth` says (a ladder shifted by two made it pick
        // level 15 instead of 13 and drew the map at a quarter scale). 512 pt
        // tiles are not available on this view.
        let tileDevicePixels = 256.0
        let displayPoints = Int((tileDevicePixels / max(1.0, UIScreen.main.scale)).rounded())
        serviceRegistrations.add(state.serviceRegistry.register(
            RasterTilePreferenceKey.self,
            FixedRasterTilePreference(preferredTileSize: max(1, displayPoints))
        ))
        NSLog("[MapConductor][ArcGIS] bind begin")
        didBind = true

        let holder = ArcGISMapViewHolder(container: container)
        let raster = ArcGISRasterLayerController(scene: container.scene)
        self.hullPolygonController = ArcGISPolygonOverlayController(
            polygonLayer: hullPolygonLayer
        )
        let controller = ArcGISMapViewController(
            holder: holder,
            markerController: ArcGISMarkerController(
                markerLayer: markerLayer,
                container: container,
                onUpdateInfoBubble: { [weak self] id in
                    self?.infoBubbleCoordinator?.updateInfoBubblePosition(for: id)
                }
            ),
            polylineController: ArcGISPolylineOverlayController(polylineLayer: polylineLayer),
            polygonController: ArcGISPolygonOverlayController(polygonLayer: polygonLayer),
            circleController: ArcGISCircleOverlayController(circleLayer: circleLayer),
            groundImageController: ArcGISGroundImageController(scene: container.scene),
            rasterLayerController: raster,
            serviceRegistry: state.serviceRegistry
        )
        self.controller = controller
        // Many polygons are drawn into raster tiles and shown as one tiled layer
        // (under the graphics overlays); taps still resolve against the original shapes.
        let polygonTiler = PolygonTiler()
        polygonTiler.onTemplate = { [weak raster] template, tileSize in
            if let template {
                await raster?.upsert(state: PolygonTiler.rasterLayerState(template: template, tileSize: tileSize))
            } else {
                await raster?.removeById(PolygonTiler.layerId)
            }
        }
        controller.polygonController.tiler = polygonTiler
        // Many polylines likewise, in their own raster layer in the polyline band
        // (under the natively drawn polylines); taps still resolve against the original lines.
        let polylineTiler = PolylineTiler()
        polylineTiler.onTemplate = { [weak raster] template, tileSize in
            if let template {
                await raster?.upsert(state: PolylineTiler.rasterLayerState(template: template, tileSize: tileSize))
            } else {
                await raster?.removeById(PolylineTiler.layerId)
            }
        }
        controller.polylineController.tiler = polylineTiler
        let circleTiler = CircleTiler()
        circleTiler.onTemplate = { [weak raster] template, tileSize in
            if let template {
                await raster?.upsert(state: CircleTiler.rasterLayerState(template: template, tileSize: tileSize))
            } else {
                await raster?.removeById(CircleTiler.layerId)
            }
        }
        controller.circleController.tiler = circleTiler

        // クリックカスケードとスロット解決がここから kind で引く。
        // **登録を忘れるとタップに反応しなくなる。**
        controller.registerOverlayController(controller.markerController)
        controller.registerOverlayController(controller.circleController)
        controller.registerOverlayController(controller.polylineController)
        controller.registerOverlayController(controller.polygonController)
        controller.registerOverlayController(controller.groundImageController)
        // ラスターレイヤも登録する。タップには関わらないが、**ベクタースタイルを
        // 描けない backend に渡すラスタータイルの載せ先がここ**で、
        // `MapViewStyleHost.upsertRaster` はこのレジストリからしか
        // `RasterLayerMounting` を見つけられない。登録を落としていたため
        // ArcGIS だけ、スタイルはコンパイルされるのにタイルが 1 枚も出なかった
        // （診断も出ない: 載せ先が無いことは `MCLog.map` にしか書かれない）。
        // 他の 11 プロバイダは最初から登録している。
        controller.registerOverlayController(controller.rasterLayerController)

        let binder = MapViewBinder()
        self.binder = binder
        state.setController(controller)
        if state.mapDesignType.getValue() != createdDesignId { controller.setMapDesignType(state.mapDesignType) }
        // 拡張モジュール（ヒートマップ等）がオーバーレイコントローラを登録できるようにする。
        serviceRegistrations.add(state.serviceRegistry.register(OverlayControllerRegistryKey.self, controller.overlayControllers))
        // android-for-arcgis がコントローラ生成直後に setCameraRestriction するのと同じ位置。
        controller.setCameraRestriction(cameraRestriction)
        state.setSceneViewHolder(controller.typedHolder)
        controller.setMapClickListener(listener: onMapClick)
        controller.setMapLongClickListener(listener: onMapLongClick)
        controller.setCameraMoveStartListener(listener: onCameraMoveStart)
        // state のカメラも地図に追従させる（他プロバイダと同じく、移動中・停止時の両方）。
        // 以前は callback だけに渡していて、`state.cameraPosition` が初期値のまま止まっていた。
        controller.setCameraMoveListener(listener: { [weak state] position in
            state?.updateCameraPosition(position)
            onCameraMove?(position)
        })
        controller.setCameraMoveEndListener(listener: { [weak state] position in
            state?.updateCameraPosition(position)
            onCameraMoveEnd?(position)
        })
        controller.setMapDesignTypeChangeListener(listener: { [weak state] value in state?.onMapDesignTypeChange(value: value) })

        let markerController = controller.markerController
        markerController.markerTileRasterLayerCallback = { [weak self] state in
            guard let self else { return }
            self.currentMarkerTileRasterLayer = state
            // マーカーの変化で層だけが作り直されたときは content の同期が来ない。
            // ここで流さないと、次に画面が描き直されるまで古いタイルのまま残る。
            self.syncRasterLayers()
        }

        let infoBubbleCoordinator = InfoBubbleOverlayCoordinator(
            container: infoBubbleContainer,
            project: { [weak self] point in
                guard let proxy = self?.container.proxy?.proxy else { return nil }
                return proxy.screenPoint(fromLocation: point.toArcGISPoint(spatialReference: .wgs84))?.screenPoint
            },
            projectionGate: Self.screenProjectionGate(state: state, feature: "InfoBubble"),
            resolveMarkerStateForIcon: { [weak markerController] id, bubbleMarker in
                markerController?.markerManager.getEntity(id)?.state ?? bubbleMarker
            },
            iconMetrics: { markerState in
                let icon = (markerState.icon ?? DefaultMarkerIcon()).toBitmapIcon()
                return MarkerIconMetrics(size: icon.size, anchor: icon.anchor, infoAnchor: icon.infoAnchor)
            }
        )
        self.infoBubbleCoordinator = infoBubbleCoordinator

        // Screen-space marker animation layer: shares the info-bubble
        // container (inserted below the bubbles) and the same projection.
        markerAnimationCoordinator = MarkerAnimationOverlayCoordinator(
            container: infoBubbleContainer,
            project: { [weak self] point in
                guard let proxy = self?.container.proxy?.proxy else { return nil }
                return proxy.screenPoint(fromLocation: point.toArcGISPoint(spatialReference: .wgs84))?.screenPoint
            },
            projectionGate: Self.screenProjectionGate(state: state, feature: "marker animation overlay"),
            store: binder.scope.markerAnimations
        )
        binder.bindOverlays(
            // While a strategy (clustering) draws the markers, the plain
            // controller holds none: the list is handed again when that changes.
            markers: OverlaySink(
                add: { [weak self, weak markerController] states in
                    await markerController?.add(data: self?.hasConnectedStrategy == true ? [] : states)
                },
                update: { [weak self, weak markerController] state in
                    guard self?.hasConnectedStrategy != true else { return }
                    await markerController?.update(state: state)
                }
            ),
            circles: OverlaySink(controller.circleController),
            polylines: OverlaySink(controller.polylineController),
            polygons: OverlaySink(controller.polygonController),
            groundImages: OverlaySink(controller.groundImageController),
            rasterLayers: OverlaySink(controller.rasterLayerController),
            infoBubbles: infoBubbleCoordinator,
            markerAnimations: { [weak markerController] in markerController?.renderer.animationOverlay = $0 }
        )
        NSLog("[MapConductor][ArcGIS] bind end")
    }

    func unbind(state: ArcGISMapViewState) {
        // 2D and 3D share a state. A departing view must remove only its
        // own registrations, preserving any replacement already mounted.
        styleHost.dispose()
        serviceRegistrations.disposeAll()
        NSLog("[MapConductor][ArcGIS] unbind begin")
        dragState = .idle
        // Finishes the running marker animations and takes the bubbles off.
        binder?.unbindOverlays()
        binder = nil
        markerAnimationCoordinator?.unbind()
        markerAnimationCoordinator = nil
        infoBubbleCoordinator = nil
        // 登録済みオーバーレイコントローラ（拡張モジュール含む）を破棄する。
        controller?.destroy()
        state.setController(nil as ArcGISMapViewController?)
        state.setSceneViewHolder(nil)
        controller = nil
        strategyMarkerSubscriptions.values.forEach { $0.cancel() }
        strategyMarkerSubscriptions.removeAll()
        strategyMarkerStatesById.removeAll()
        strategyMarkerRenderer?.unbind()
        strategyMarkerRenderer = nil
        strategyMarkerController?.destroy()
        strategyMarkerController = nil
        hullPolygonController = nil
        markersHandedToStrategy = false
        didBind = false
        NSLog("[MapConductor][ArcGIS] unbind end")
    }

    /// 「1秒長押し → ドラッグ」の移動ハンドラ。最初の移動でホールド地点のマーカーを掴み、
    /// 以降の移動でマーカーを追従させる（android の long-press ドラッグ相当）。
    func handleHoldDrag(location: CGPoint, start: CGPoint) {
        guard let controller else { return }
        if !holdDragActive {
            holdDragActive = true
            Task {
                let started = await controller.handleMarkerDragStart(screenPoint: start, mapPoint: nil)
                if started {
                    _ = await controller.handleMarkerDrag(screenPoint: location)
                } else {
                    holdDragActive = false
                }
            }
        } else {
            Task { _ = await controller.handleMarkerDrag(screenPoint: location) }
        }
    }

    func handleHoldDragEnd() {
        guard holdDragActive else { return }
        holdDragActive = false
        _ = controller?.finishMarkerDrag()
    }

    func handleDragChanged(screenPoint: CGPoint, mapPoint: Point?) {
        guard let controller else { return }
        switch dragState {
        case .dragging:
            if let mapPoint {
                _ = controller.handleMarkerDrag(mapPoint: mapPoint)
            } else {
                Task { [weak controller] in
                    _ = await controller?.handleMarkerDrag(screenPoint: screenPoint)
                }
            }
        case .idle:
            break
        }
    }

    func handleDragEnded(screenPoint: CGPoint, mapPoint: Point?) {
        guard let controller else {
            dragState = .idle
            return
        }

        switch dragState {
        case .dragging:
            if let mapPoint {
                _ = controller.handleMarkerDragEnd(mapPoint: mapPoint)
            } else {
                Task { [weak controller] in
                    _ = await controller?.handleMarkerDragEnd(screenPoint: screenPoint)
                }
            }
        case .idle:
            break
        }
        dragState = .idle
    }

    func handleDragCancelled() {
        _ = controller?.cancelMarkerDrag()
        dragState = .idle
    }

    func handleDragInteractionEnded() {
        // ホールドドラッグが何らかの理由で onEnded を受け取れなかった場合の保険。
        if holdDragActive {
            holdDragActive = false
            _ = controller?.finishMarkerDrag()
        }
        guard dragState == .dragging else { return }
        _ = controller?.finishMarkerDrag()
        dragState = .idle
    }

    func refreshDirectTileLayers() {
        Task { [weak self] in
            await self?.controller?.rasterLayerController.refreshDirectLayers()
        }
    }

    func notifyCameraMove(camera: Camera) {
        // `raw.position` は画面中心。外へはターゲット（パディングの残りの中央）と視野角を出す。
        let raw = camera.toMapCameraPosition(
            logicalTiltHint: controller?.lastLogicalTilt,
            viewportSize: container.viewportSize
        )
        let position = CameraPaddingEmulation.restored(
            raw,
            paddings: container.lastPaddings,
            fov: container.verticalFieldOfView,
            viewportSize: container.viewportSize ?? .zero
        )
        container.lastCameraPosition = position
        // The in-process tile callback holds back requests for levels the
        // camera is not looking at; this is how it knows which level that is.
        controller?.rasterLayerController.renderer.cameraMoved(unifiedZoom: position.zoom)
        controller?.notifyCameraMove(position)

        cameraMoveEndWorkItem?.cancel()
        let viewportSize = container.viewportSize
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // A programmatic move (fly-to, fitBounds) ends no interaction, so
            // the rebuild that re-requests a level answered transparent has to
            // come from here.
            if self.controller?.rasterLayerController.renderer.directLayersNeedRebuild() == true {
                self.refreshDirectTileLayers()
            }
            // 可視領域はカメラの幾何から出すので、画面中心のカメラ（raw）で計算する。
            let vr = Self.computeVisibleRegion(for: raw, viewportSize: viewportSize)
            let posWithVR = position.copy(visibleRegion: vr)
            // 範囲・ズーム制限に違反していれば矩形内へ引き戻す（ArcGIS はネイティブの範囲制限
            // API が無いため）。再適用すると viewpointChanged が再発火し、そこでは補正不要に
            // なり通常フローへ進む。android-for-arcgis と同一仕様。
            if self.controller?.applyCameraRestrictionCorrectionIfNeeded(posWithVR) == true { return }
            self.controller?.notifyCameraMoveEnd(posWithVR)
            Task { [weak self] in
                await self?.strategyMarkerController?.onCameraChanged(mapCameraPosition: posWithVR)
            }
        }
        cameraMoveEndWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + cameraMoveEndDebounceSeconds, execute: workItem)
    }

    private static func computeVisibleRegion(for position: MapCameraPosition, viewportSize: CGSize?) -> VisibleRegion? {
        // 2D 側（ArcGISMapView2D）と同一の計算を使う。実体は ArcGISVisibleRegion.swift。
        arcGISComputeVisibleRegion(for: position, viewportSize: viewportSize)
    }

    func syncInfoBubbles(_ bubbles: [InfoBubble]) {
        binder?.applyInfoBubbles(bubbles)
    }

    func updateInfoBubbleLayouts() {
        infoBubbleCoordinator?.updateAllLayouts()
    }

    /// strategy 由来のマーカーを含めたフィンガープリント。
    var strategyFingerprint: Int {
        var hasher = Hasher()
        connectedStrategyMarkers.forEach {
            hasher.combine($0.id)
            hasher.combine($0.position.latitude)
            hasher.combine($0.position.longitude)
        }
        hasher.combine(hasConnectedStrategy)
        return hasher.finalize()
    }

    // MARK: - MarkerRenderingSupport
    //
    // ArcGIS は StrategyMarkerManager を使わず独自にレンダラーを持つため、モデル自身が
    // capability を実装する。引き当ての向きは他プロバイダと同じで、クラスタリング側が
    // MapServiceRegistry から解決して connect を呼ぶ。

    @discardableResult
    func connect(strategy: Any, markers: [MarkerState]) -> Bool {
        guard strategy is AnyMarkerRenderingStrategy<Graphic> else { return false }
        strategyConnectedThisPass = true
        connectStrategyRendering(strategy)
        hasConnectedStrategy = true
        syncMarkers(markers)
        return true
    }

    func syncMarkers(_ markers: [MarkerState]) {
        connectedStrategyMarkers = markers
        syncStrategyMarkers(markers)
    }

    func disconnect() {
        connectStrategyRendering(nil)
    }

    /// `clearOverlays()` から呼ばれる。strategy は接続したまま、描いたマーカーだけを消す。
    /// 同じインスタンスの一覧が送られている間は描かず、顔ぶれが変わるか作り直された state が
    /// 来たら描き直す（StrategyMarkerManager.clearMarkers・オーバーレイのコレクタと同じ）。
    func clearMarkers() async {
        strategyClearedUntilListChanges = true
        await strategyMarkerController?.clear()
    }

    /// ``clearMarkers()`` の後、一覧が変わるまで描かない印。
    private var strategyClearedUntilListChanges = false

    func beginContentPass() {
        strategyConnectedThisPass = false
    }

    func endContentPass() {
        if !strategyConnectedThisPass, hasConnectedStrategy {
            disconnect()
        }
    }

    private func connectStrategyRendering(_ anyStrategy: Any?) {
        if let strategy = anyStrategy as? AnyMarkerRenderingStrategy<Graphic> {
            if strategyMarkerController == nil ||
                strategyMarkerController?.markerManager !== strategy.markerManager {
                strategyMarkerRenderer?.unbind()
                let renderer = ArcGISMarkerRenderer(markerLayer: markerLayer, container: container)
                strategyMarkerRenderer = renderer
                strategyMarkerController = ArcGISStrategyController(strategy: strategy, renderer: renderer)
                strategyClearedUntilListChanges = false
                // find() の android 同等 screen 空間判定用に geo→screen 投影を注入する。
                strategyMarkerController?.markerProjector = { [weak self] geo in
                    guard let proxy = self?.container.proxy?.proxy else { return nil }
                    return proxy.screenPoint(fromLocation: geo.toArcGISPoint(spatialReference: .wgs84))?.screenPoint
                }
                Task { [weak self] in
                    guard let self else { return }
                    let pos = self.container.lastCameraPosition
                    let vr = Self.computeVisibleRegion(for: pos, viewportSize: self.container.viewportSize)
                    let posWithVR = MapCameraPosition(
                        position: pos.position,
                        zoom: pos.zoom,
                        bearing: pos.bearing,
                        tilt: pos.tilt,
                        paddings: pos.paddings,
                        visibleRegion: vr
                    )
                    await self.strategyMarkerController?.onCameraChanged(mapCameraPosition: posWithVR)
                }
            }
        } else {
            strategyMarkerSubscriptions.values.forEach { $0.cancel() }
            strategyMarkerSubscriptions.removeAll()
            strategyMarkerStatesById.removeAll()
            strategyMarkerRenderer?.unbind()
            strategyMarkerRenderer = nil
            strategyMarkerController?.destroy()
            strategyMarkerController = nil
            connectedStrategyMarkers = []
            hasConnectedStrategy = false
        }
    }

    private func syncStrategyMarkers(_ markers: [MarkerState]) {
        guard let controller = strategyMarkerController else { return }
        let newIds = Set(markers.map { $0.id })
        let oldIds = Set(strategyMarkerStatesById.keys)
        var shouldSyncList = newIds != oldIds

        var newStatesById: [String: MarkerState] = [:]
        for state in markers {
            if let existing = strategyMarkerStatesById[state.id], existing !== state {
                strategyMarkerSubscriptions[state.id]?.cancel()
                strategyMarkerSubscriptions.removeValue(forKey: state.id)
                shouldSyncList = true
            }
            newStatesById[state.id] = state
        }
        strategyMarkerStatesById = newStatesById
        if strategyClearedUntilListChanges {
            guard shouldSyncList else { return }
            strategyClearedUntilListChanges = false
        }

        let removedIds = oldIds.subtracting(newIds)
        for id in removedIds {
            strategyMarkerSubscriptions[id]?.cancel()
            strategyMarkerSubscriptions.removeValue(forKey: id)
        }

        if shouldSyncList {
            Task { [weak self] in
                guard self != nil else { return }
                await controller.add(data: markers)
            }
        }
        for state in markers { subscribeToStrategyMarker(state) }
    }

    private func subscribeToStrategyMarker(_ state: MarkerState) {
        guard strategyMarkerSubscriptions[state.id] == nil else { return }
        strategyMarkerSubscriptions[state.id] = state.asFlow()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.strategyMarkerStatesById[state.id] != nil else { return }
                Task { [weak self] in
                    await self?.strategyMarkerController?.update(state: state)
                }
            }
    }

    /// content のラスターレイヤに、タイル方式マーカーの層を合流させて流す。
    private func syncRasterLayers() {
        let tileLayer = currentMarkerTileRasterLayer.map { [$0] } ?? []
        // The binder holds the content's layers; these go on top.
        binder?.hostRasterLayers = tileLayer
    }

    func updateContent(_ content: MapViewContent) async {
        guard let controller else {
            NSLog("[MapConductor][ArcGIS] updateContent skipped because controller is nil")
            return
        }
        binder?.apply(content)
        controller.markerController.tilingOptions = binder?.scope.markerTilingOptions ?? .Default
        if markersHandedToStrategy != hasConnectedStrategy {
            markersHandedToStrategy = hasConnectedStrategy
            binder?.scope.markerCollector.flush()
        }
        contentRasterLayers = content.rasterLayers.map { $0.state }
        syncRasterLayers()
        controller.polygonController.tiler?.refreshIfServerMoved()
        if controller.polylineController.tiler?.setOptions(binder?.scope.polylineTilingOptions ?? .Default) == true { binder?.scope.polylineCollector.flush() }
        if controller.circleController.tiler?.setOptions(binder?.scope.circleTilingOptions ?? .Default) == true { binder?.scope.circleCollector.flush() }
        controller.polylineController.tiler?.refreshIfServerMoved()
        controller.circleController.tiler?.refreshIfServerMoved()
        for handler in content.polygonSyncHandlers {
            let hullController = hullPolygonController
            handler.bindPolygonSync { [weak hullController] states in
                await hullController?.add(data: states)
            }
        }
    }
}

private enum MarkerDragState {
    case idle
    case dragging
}

/// The 3D `SceneView` exposes only `interactiveNavigationDisabled`, an
/// all-or-nothing switch, so individual gestures cannot be turned off. `scroll`
/// is approximated by swallowing drags in an overlay (see `topContent` above);
/// the rest have no equivalent. Use `ArcGISMapView2D`, which supports pan, zoom
/// and rotate individually, when you need that control.
private func warnUnsupportedSceneGestures(_ ui: MapUISettings) {
    for (requested, gesture) in [
        (ui.zoomGesture, MapGesture.zoom),
        (ui.rotateGesture, MapGesture.rotate),
        (ui.tiltGesture, MapGesture.tilt),
    ] {
        MapUISettingsDiagnostics.warnIfRequested(
            requested,
            gesture: gesture,
            provider: "ArcGIS (3D SceneView)",
            reason: "SceneView can only disable all navigation at once; use ArcGISMapView2D for per-gesture control"
        )
    }
}
