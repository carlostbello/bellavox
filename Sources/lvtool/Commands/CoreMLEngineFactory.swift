import Foundation
import LVCore
import LVDiarization
import LVModelAssets
import LVParakeet

/// Engine factory over verified local assets. Called on the scheduler thread, so the expensive
/// size + SHA-256 verification runs there, immediately before the engine is constructed.
struct CoreMLEngineFactory: EngineFactory {
    let assets: ModelAssetStore

    func makeASR() throws -> any ASREngine {
        ParakeetEngine(component: try assets.verify(.asr))
    }

    func makeDiarizer() throws -> any Diarizer {
        SortformerDiarizer(component: try assets.verify(.diarizer))
    }
}
