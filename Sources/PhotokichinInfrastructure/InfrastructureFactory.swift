import Foundation
import PhotokichinApplication

private struct LiveCatalogRepositoryFactory: CatalogRepositoryFactory {
    let classifier: any MediaFormatClassifying

    func open(libraryRoot: URL) throws -> any CatalogRepository {
        try CatalogStore(libraryRoot: libraryRoot, classifier: classifier)
    }
}

@MainActor
package enum InfrastructureFactory {
    package static func makeAppDependencies() -> AppDependencies {
        let composition = InfrastructureComposition.production()
        let catalogFactory = LiveCatalogRepositoryFactory(classifier: composition.mediaClassifier)
        let scanner = PhotoScanner(
            classifier: composition.mediaClassifier,
            traversalPolicy: composition.traversalPolicy
        )
        let mediaReader = ImageIOMediaReader(pipeline: composition.metadataPipeline)
        let transfer = FileTransferService(mediaReader: mediaReader)
        let volumeMonitor = VolumeMonitor()
        let cameraMonitor = CameraMonitor(
            classifier: composition.mediaClassifier,
            cameraSupportResolver: composition.cameraSupportResolver,
            metadataReader: mediaReader
        )
        let sceneAnalyzer = VisionSceneAnalyzer(reader: mediaReader, cacheURL: URL.cachesDirectory.appending(path: "Photokichin/scene-features.sqlite"))
        let useCases = AppUseCases(
            browsePhotos: BrowsePhotosUseCase(scanner: scanner),
            openCatalog: OpenCatalogUseCase(factory: catalogFactory),
            importPhotos: ImportPhotosUseCase(transfer: transfer),
            copyPhotos: CopyPhotosUseCase(transfer: transfer),
            deletePhotos: DeletePhotosUseCase(transfer: transfer),
            sharePhotos: SharePhotosUseCase(transfer: transfer),
            mediaReader: mediaReader,
            photoReviewer: LocalPhotoReviewer(reader: mediaReader, sceneAnalyzer: sceneAnalyzer),
            sceneAnalyzer: sceneAnalyzer,
            ejectVolume: EjectVolumeUseCase(ejector: VolumeEjectorService())
        )
        return AppDependencies(
            volumeMonitor: volumeMonitor,
            cameraMonitor: cameraMonitor,
            useCases: useCases
        )
    }
}
