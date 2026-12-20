import CoreGraphics
import CoreLocation
import MapLibre
@_spi(MapConductorDriver) import MapConductorCore
import UIKit

@MainActor
final class MapLibreMarkerController: AbstractMarkerController<MLNPointFeature, MapLibreMarkerRenderer> {
    private weak var mapView: MLNMapView?

    /// スタイル読み込み待ちの取り込み。捨てずに保留し、`onStyleLoaded` で流す。
    /// 「なぜ待つ必要があるか」は `DeferredUntilReady` の説明にある（実測 51 秒の件）。
    private lazy var styleGate = DeferredUntilReady<[MarkerState]> { [weak self] states in
        Task { [weak self] in await self?.add(data: states) }
    }

    private var eventController: MapLibreMarkerEventController?
    let onUpdateInfoBubble: (String) -> Void

    // MARK: - Marker tiling

    var tilingOptions: MarkerTilingOptions = .Default
    private var tileRenderer: MarkerTileRenderer<MLNPointFeature>?
    private var tileRouteId: String?
    private var tileVersion: Int64 = 0
    private var tiledMarkerIds: Set<String> = []
    /// Markers tiled while the style was loading. Their tile layer goes on the
    /// map in `onStyleLoaded`, and their `onAdded` waits for it.
    private var tiledAwaitingStyle: [MarkerState] = []
    private var tileSourceId: String?
    private var tileLayerId: String?
    private var lastServerBaseUrl: String = ""
    private let defaultMarkerIconForTiling: BitmapIcon = DefaultMarkerIcon().toBitmapIcon()

    init(mapView: MLNMapView?, onUpdateInfoBubble: @escaping (String) -> Void) {
        self.mapView = mapView
        self.onUpdateInfoBubble = onUpdateInfoBubble

        let markerManager = MarkerManager<MLNPointFeature>.defaultManager()
        let layer = MarkerLayer(
            sourceId: "mapconductor-markers-source-\(UUID().uuidString)",
            layerId: "mapconductor-markers-layer-\(UUID().uuidString)"
        )

        let renderer = MapLibreMarkerRenderer(
            mapView: mapView,
            markerManager: markerManager,
            markerLayer: layer
        )

        super.init(markerManager: markerManager, renderer: renderer)

        self.eventController = MapLibreMarkerEventController(mapView: mapView, markerController: self)
    }

    private static var retinaAwareTileSize: Int {
        256 * max(1, Int(UIScreen.main.scale))
    }

    private func setupTileRenderer() {
        let routeId = "mapconductor-markers-\(UUID().uuidString)"
        let contentScale = Double(UIScreen.main.scale)
        let baseCallback = tilingOptions.iconScaleCallback
        let scaledCallback: ((MarkerState, Int) -> Double)? = { state, zoom in
            (baseCallback?(state, zoom) ?? 1.0) * contentScale
        }
        let renderer = MarkerTileRenderer<MLNPointFeature>(
            markerManager: markerManager,
            tileSize: Self.retinaAwareTileSize,
            cacheSizeBytes: tilingOptions.cacheSize,
            debugTileOverlay: tilingOptions.debugTileOverlay,
            iconScaleCallback: scaledCallback,
            // Tile pixels, not points: the cell is compared against the
            // destination rectangles the renderer has already rounded into the
            // tile's own pixel grid. android-sdk passes the value through the
            // same way, so the two show the same density at the same zoom.
            declutterPx: tilingOptions.declutterPx
        )
        TileServerRegistry.get().register(routeId: routeId, provider: renderer)
        tileRenderer = renderer
        tileRouteId = routeId
    }

    func onStyleLoaded(_ style: MLNStyle) {
        MCLog.marker("MapLibreMarkerController.onStyleLoaded tiledCount=\(tiledMarkerIds.count)")
        renderer.onStyleLoaded(style)
        // Re-attach tile raster layer if there are already tiled markers
        if !tiledMarkerIds.isEmpty {
            updateTileLayer(style: style, hasTiledMarkers: true)
        }
        reportTiledAwaitingStyle()
        styleGate.markReady()
    }

    func handleTap(at point: CGPoint) -> Bool {
        eventController?.handleTap(at: point) ?? false
    }

    func handleLongPress(_ recognizer: UILongPressGestureRecognizer) -> Bool {
        eventController?.handleLongPress(recognizer) ?? false
    }

    /// The marker list, from the scope's marker collector (``MapViewBinder``),
    /// whenever it changes; a change in place comes to `update(state:)`.
    /// Before the style has loaded it is kept and drawn once it has.
    func submit(_ states: [MarkerState]) {
        if styleGate.isReady { refreshTileLayerIfNeeded() }
        styleGate.submit(states)
    }

    /// The tile server may have been restarted on another port: called on
    /// every content, as the list itself only comes when it changes.
    func refreshTilesIfServerMoved() {
        if styleGate.isReady { refreshTileLayerIfNeeded() }
    }

    func getMarkerState(for id: String) -> MarkerState? {
        markerManager.getEntity(id)?.state
    }

    func getIcon(for state: MarkerState) -> BitmapIcon {
        let resolvedIcon = state.icon ?? DefaultMarkerIcon()
        return resolvedIcon.toBitmapIcon()
    }

    // MARK: - Tiled marker override

    override func update(state: MarkerState) async {
        await super.update(state: state)
        // For tiled markers, position changes don't propagate through the regular renderer path.
        // Invalidate the tile cache so the new position appears on the raster overlay.
        guard tiledMarkerIds.contains(state.id), let tileRenderer else { return }
        tileRenderer.invalidate()
        tileVersion += 1
        if let style = mapView?.style {
            updateTileLayer(style: style, hasTiledMarkers: true)
        }
    }

    override func add(data: [MarkerState]) async {
        guard tilingOptions.enabled else {
            MCLog.marker("MapLibreMarkerController.add tilingDisabled count=\(data.count)")
            await super.add(data: data)
            return
        }
        if tileRenderer == nil { setupTileRenderer() }

        let shouldTileAll = data.count >= tilingOptions.minMarkerCount
        MCLog.marker("MapLibreMarkerController.add count=\(data.count) minMarkerCount=\(tilingOptions.minMarkerCount) shouldTileAll=\(shouldTileAll)")
        var localTiledMarkerIds = tiledMarkerIds
        let result = await MarkerIngestionEngine.ingest(
            data: data,
            markerManager: markerManager,
            renderer: renderer,
            defaultMarkerIcon: defaultMarkerIconForTiling,
            tilingEnabled: tilingOptions.enabled,
            tiledMarkerIds: &localTiledMarkerIds,
            addedTracker: addedTracker,
            shouldTile: { [shouldTileAll] _ in shouldTileAll }
        )
        tiledMarkerIds = localTiledMarkerIds
        MCLog.marker("MapLibreMarkerController.add ingest done tiledDataChanged=\(result.tiledDataChanged) hasTiledMarkers=\(result.hasTiledMarkers) tiledCount=\(tiledMarkerIds.count) style=\(mapView?.style != nil)")

        if result.tiledDataChanged, let tileRenderer {
            tileRenderer.invalidate()
            tileVersion += 1
            if let style = mapView?.style {
                updateTileLayer(style: style, hasTiledMarkers: result.hasTiledMarkers)
            } else {
                MCLog.marker("MapLibreMarkerController.add skipped updateTileLayer: style not loaded")
            }
        }

        // The newly tiled markers are on the map once their tile layer is. While
        // the style loads there is no layer: `onStyleLoaded` adds it, and reports
        // these then.
        if mapView?.style != nil {
            await addedTracker.admitAndNotify(result.tiledAdded)
        } else {
            tiledAwaitingStyle.append(contentsOf: result.tiledAdded)
        }
    }

    private func refreshTileLayerIfNeeded() {
        guard !tiledMarkerIds.isEmpty, let style = mapView?.style else { return }
        let server = TileServerRegistry.get()
        guard server.baseUrl != lastServerBaseUrl else { return }
        MCLog.marker("MapLibreMarkerController.refreshTileLayerIfNeeded serverRestarted oldUrl=\(lastServerBaseUrl) newUrl=\(server.baseUrl)")
        updateTileLayer(style: style, hasTiledMarkers: true)
    }

    private func updateTileLayer(style: MLNStyle, hasTiledMarkers: Bool) {
        guard let routeId = tileRouteId else { return }
        let server = TileServerRegistry.get()
        lastServerBaseUrl = server.baseUrl
        let urlTemplate = server.urlTemplate(routeId: routeId, version: tileVersion)
        let sourceId = tileSourceId ?? "mapconductor-tile-markers-source-\(routeId)"
        let layerId = tileLayerId ?? "mapconductor-tile-markers-layer-\(routeId)"
        tileSourceId = sourceId
        tileLayerId = layerId
        MCLog.marker("MapLibreMarkerController.updateTileLayer hasTiledMarkers=\(hasTiledMarkers) version=\(tileVersion) urlTemplate=\(urlTemplate)")

        // Remove old layer/source
        if let existingLayer = style.layer(withIdentifier: layerId) {
            style.removeLayer(existingLayer)
        }
        if let existingSource = style.source(withIdentifier: sourceId) {
            style.removeSource(existingSource)
        }

        guard hasTiledMarkers else { return }

        let options: [MLNTileSourceOption: Any] = [.tileSize: NSNumber(value: 256)]
        let source = MLNRasterTileSource(identifier: sourceId, tileURLTemplates: [urlTemplate], options: options)
        let layer = MLNRasterStyleLayer(identifier: layerId, source: source)
        style.addSource(source)
        // マーカーのタイルはマーカーと同じ帯。
        MapLibreOverlayStacking.insert(layer, OverlayStackKey(.marker), into: style)
    }

    /// Hit-test tiled markers at the given screen point (pts). Returns true if a clickable marker was found.
    func handleTiledMarkerTap(at screenPoint: CGPoint) -> Bool {
        MCLog.marker("MapLibreMarkerController.handleTiledMarkerTap point=\(screenPoint) tiledCount=\(tiledMarkerIds.count)")
        guard !tiledMarkerIds.isEmpty, let mapView, let tileRenderer else { return false }
        let state = tileRenderer.hitTest(
            screenPoint: screenPoint,
            markerIds: tiledMarkerIds,
            zoom: Int(mapView.zoomLevel.rounded()),
            unproject: { point in
                let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
                return GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
            }
        ) { point in
            mapView.convert(
                CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude),
                toPointTo: mapView
            )
        }

        if let state {
            MCLog.marker("MapLibreMarkerController.handleTiledMarkerTap hit id=\(state.id)")
            dispatchClick(state: state)
            return true
        }
        MCLog.marker("MapLibreMarkerController.handleTiledMarkerTap miss")
        return false
    }

    /// The markers tiled while the style loaded are on the map now that their
    /// tile layer is. Those removed or drawn natively since are not reported
    /// here (a native one was reported when it was drawn).
    private func reportTiledAwaitingStyle() {
        guard !tiledAwaitingStyle.isEmpty else { return }
        let landed = tiledAwaitingStyle.filter { tiledMarkerIds.contains($0.id) }
        tiledAwaitingStyle.removeAll()
        Task { [addedTracker] in await addedTracker.admitAndNotify(landed) }
    }

    func unbind() {
        tiledAwaitingStyle.removeAll()
        styleGate.reset()
        if let routeId = tileRouteId {
            TileServerRegistry.get().unregister(routeId: routeId)
        }
        tileRenderer = nil
        tileRouteId = nil
        tiledMarkerIds.removeAll()
        eventController?.unbind()
        eventController = nil
        renderer.unbind()
        mapView = nil
        destroy()
    }
}
