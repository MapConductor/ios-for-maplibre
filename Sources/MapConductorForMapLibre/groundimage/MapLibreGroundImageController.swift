import CoreLocation
@_spi(MapConductorDriver) import MapConductorCore
import MapLibre

@MainActor
final class MapLibreGroundImageController: SlottedOverlayController {
    private weak var mapView: MLNMapView?
    private weak var loadedStyle: MLNStyle?
    private let renderer: MapLibreGroundImageOverlayRenderer
    private let groundImageManager: GroundImageManager<MapLibreGroundImageHandle>
    /// Which ground images have reached the map, for their `onAdded`.
    private let addedTracker = OverlayAddedTracker()

    /// スタイル読み込み待ちの取り込み。捨てずに保留し、`onStyleLoaded` で流す。
    /// 「なぜ待つ必要があるか」は `DeferredUntilReady` の説明にある。
    private lazy var styleGate = DeferredUntilReady<[GroundImageState]> { [weak self] states in
        self?.syncGroundImagesDirectly(states)
    }

    init(mapView: MLNMapView?) {
        self.mapView = mapView
        self.groundImageManager = GroundImageManager<MapLibreGroundImageHandle>()
        self.renderer = MapLibreGroundImageOverlayRenderer(mapView: mapView)
    }

    func onStyleLoaded(_ style: MLNStyle) {
        let styleChanged = loadedStyle !== style
        loadedStyle = style
        renderer.onStyleLoaded(style)

        // 新しい MLNStyle は古いスタイルに作ったソースもレイヤも持たない。覚えている
        // ハンドルを捨て、markReady が流す最後の一式で全部作り直させる。捨てないと
        // 状態の変わらない画像は「適用済み」として飛ばされ、古いスタイルと一緒に消える。
        // `MapLibreRasterLayerController.onStyleLoaded` と同じ。
        if styleChanged {
            groundImageManager.clear()
        }

        styleGate.markReady()
    }

    /// The ground image list, from the scope's collector (``MapViewBinder``),
    /// whenever it changes. Before the style has loaded it is kept and drawn
    /// once it has.
    func submit(_ states: [GroundImageState]) {
        styleGate.submit(states)
    }

    /// One image changed in place: draw the latest list again (each image is
    /// compared with what was drawn, by fingerprint).
    func update(state _: GroundImageState) {
        guard styleGate.isReady, let latest = styleGate.latest else { return }
        syncGroundImagesDirectly(latest)
    }

    func handleTap(at coordinate: CLLocationCoordinate2D) -> Bool {
        let position = GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
        guard let hit = groundImageManager.find(position: position) else { return false }
        // 配送座標の wrap は GroundImageEvent の生成時に一元化済み。
        let event = GroundImageEvent(state: hit.state, clicked: position)
        hit.state.onClick?(event)
        return true
    }

    private func syncGroundImagesDirectly(_ states: [GroundImageState]) {
        let previous = Set(groundImageManager.allEntities().map { $0.state.id })
        let newIds = Set(states.map { $0.id })
        // The app's list: anything it no longer has can be added again later.
        addedTracker.retain(newIds)
        var created: [GroundImageState] = []

        for id in previous.subtracting(newIds) {
            if let entity = groundImageManager.getEntity(id) {
                renderer.removeGroundImageSync(entity: entity)
                _ = groundImageManager.removeEntity(id)
            }
        }

        for state in states {
            if let prevEntity = groundImageManager.getEntity(state.id) {
                if prevEntity.fingerPrint != state.fingerPrint() {
                    if let handle = prevEntity.groundImage {
                        let currentEntity = GroundImageEntity(groundImage: handle, state: state)
                        if let updatedHandle = renderer.updateGroundImageSync(
                            groundImage: handle,
                            current: currentEntity,
                            prev: prevEntity
                        ) {
                            groundImageManager.registerEntity(GroundImageEntity(groundImage: updatedHandle, state: state))
                        }
                    }
                }
            } else {
                if let handle = renderer.createGroundImageSync(state: state) {
                    groundImageManager.registerEntity(GroundImageEntity(groundImage: handle, state: state))
                    created.append(state)
                }
            }
        }
        // On the main actor, right after the layers were created. A style reload
        // re-creates them without calling `onAdded` again: the tracker still has them.
        for state in addedTracker.admit(created) { state.callOnAdded() }
    }

    /// `clearOverlays()` 用。描画済みの画像を外して空にする（地図と renderer は残す）。
    ///
    /// コアの GroundImageController を継承していないので、他の種類と同じ `clear()` をここで持つ。
    /// 空の一式を styleGate へ渡すので、スタイル読み込み前でも後でも、読み込み直しても戻らない。
    func clear() async {
        styleGate.submit([])
    }

    func unbind() {
        addedTracker.reset()
        let entities = groundImageManager.allEntities()
        for entity in entities {
            renderer.removeGroundImageSync(entity: entity)
        }
        styleGate.reset()
        renderer.unbind()
        mapView = nil
        groundImageManager.destroy()
    }
    // ── SlottedOverlayController（カスケードとスロット解決） ─────────────
    //
    // ★ これを実装し忘れると、コントローラを登録してもタップに反応しない。
    //   android-for-maplibre のポリゴンが実際にそれだった。

    var zIndex: Int { 2 }

    var kind: OverlayKind { .groundImage }

    func hasId(_ id: String) -> Bool { groundImageManager.hasEntity(id) }

    func resolveTap(position: GeoPointProtocol) -> OverlayHit? {
        guard let hit = groundImageManager.find(position: position) else { return nil }
        return OverlayHit(kind: .groundImage, clicked: position) {
            // 配送座標の wrap は GroundImageEvent の生成時に一元化済み。
            hit.state.onClick?(GroundImageEvent(state: hit.state, clicked: position))
        }
    }

    func onCameraChanged(mapCameraPosition _: MapCameraPosition) async {}

    func destroy() { unbind() }

}
