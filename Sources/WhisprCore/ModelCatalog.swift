/// A file relative to the data root. Sizes are bytes; digests cover the installed bytes.
public struct ModelFile: Hashable, Sendable {
    public let path: String
    public let size: Int64
    public let sha256: String
}

public enum ModelRole: CaseIterable, Sendable {
    case recognition, voices, echo
}

public struct ModelDescriptor: Sendable {
    public let role: ModelRole
    public let sourceRevision: String
    public let ownerRevision: String?
    public let files: [ModelFile]

    init(role: ModelRole, sourceRevision: String, ownerRevision: String? = nil, files: [ModelFile]) {
        self.role = role
        self.sourceRevision = sourceRevision
        self.ownerRevision = ownerRevision
        self.files = files
    }
}

public enum ModelCatalog {
    public static let ownerRepository = "darkdepot/whispr-models"
    public static let ownerRevision: String? = "5ebf68f158e569191e55948f755a541e4acc534b"

    public static let models = [recognition, nemotron, fast128, silero, echo]

    public static let recognition = ModelDescriptor(
        role: .recognition, sourceRevision: "e9bbf2e773eedd217c6f0d3b89b9728c41332b7d", ownerRevision: ownerRevision, files: [
            ModelFile(path: "Models/GigaAMCoreML/Decoder.mlmodelc/analytics/coremldata.bin",
                      size: 243, sha256: "be2c4a1a6636fdf603e7cafecca5fa20868d19a90e8f7c93507d41316e79c045"),
            ModelFile(path: "Models/GigaAMCoreML/Decoder.mlmodelc/coremldata.bin",
                      size: 474, sha256: "f3df24598aee3dafe3619ecac9b2e54af8c012e6b332c5280bd881d6cb991b69"),
            ModelFile(path: "Models/GigaAMCoreML/Decoder.mlmodelc/metadata.json",
                      size: 3025, sha256: "318f5e34a8776020f16e09b155e9d0282bdf31d4c1b78cb79cd2c94d455dccd3"),
            ModelFile(path: "Models/GigaAMCoreML/Decoder.mlmodelc/model.mil",
                      size: 8663, sha256: "e8a7acee3987447a50e188646c8910548dd88d10a6255bbedb9f037eb2eb998c"),
            ModelFile(path: "Models/GigaAMCoreML/Decoder.mlmodelc/weights/weight.bin",
                      size: 2953280, sha256: "b139315d3c6756acf4d5bcfd4ed61d412f96a5634b996df7c93c8458cac67633"),
            ModelFile(path: "Models/GigaAMCoreML/Encoder.mlmodelc/analytics/coremldata.bin",
                      size: 243, sha256: "9e871ca0ab19785e85595aaa104b405a0aad8e789a98aea4f055ea81a1e50f6e"),
            ModelFile(path: "Models/GigaAMCoreML/Encoder.mlmodelc/coremldata.bin",
                      size: 411, sha256: "bed0cd02d3a46ec4b1447510fff4f0b5a195e08775df4c1012da8cc7c74b49e5"),
            ModelFile(path: "Models/GigaAMCoreML/Encoder.mlmodelc/metadata.json",
                      size: 2868, sha256: "6891fca40a3ad7b721ad799cf28dda03065208bf85fdd9e7b8582993b6d603d4"),
            ModelFile(path: "Models/GigaAMCoreML/Encoder.mlmodelc/model.mil",
                      size: 691160, sha256: "8232034a41488478d695997c1fb5f9a316851b27abf677aac7b8182b9a7aadb7"),
            ModelFile(path: "Models/GigaAMCoreML/Encoder.mlmodelc/weights/weight.bin",
                      size: 476354176, sha256: "2f382f57a5b03a1d98779820eab864ea29d2adfbdf4a179223e4db1bbfc1c4dc"),
            ModelFile(path: "Models/GigaAMCoreML/Joint.mlmodelc/analytics/coremldata.bin",
                      size: 243, sha256: "177bb801c49fd3e4e0d16b9e55b9232b30900fc5320d3a76a1af5104842eaa0f"),
            ModelFile(path: "Models/GigaAMCoreML/Joint.mlmodelc/coremldata.bin",
                      size: 397, sha256: "ee80bace21568bc1a5836f58a9915b057dbee18f758be5d93e30b728b744bab0"),
            ModelFile(path: "Models/GigaAMCoreML/Joint.mlmodelc/metadata.json",
                      size: 1985, sha256: "ed7261e503315ecf5da26a79c21053d4a3e63a2bc61cad65385c518c3f81ad7c"),
            ModelFile(path: "Models/GigaAMCoreML/Joint.mlmodelc/model.mil",
                      size: 5460, sha256: "8303d8ef02ca003be92a97d3abf1084213bf800d9954ffba38575334e7c6f0c4"),
            ModelFile(path: "Models/GigaAMCoreML/Joint.mlmodelc/weights/weight.bin",
                      size: 1356098, sha256: "ffca51a11bc45709f621b35e50f16b5cab2577c0cf4d1dd91eae11ac1dbbe158"),
            ModelFile(path: "Models/GigaAMCoreML/VAD.mlmodelc/analytics/coremldata.bin",
                      size: 243, sha256: "3fc3767364fc67d01d6d90dc8080af15659dbb90e39d8dc4403dc55f57a0309d"),
            ModelFile(path: "Models/GigaAMCoreML/VAD.mlmodelc/coremldata.bin",
                      size: 417, sha256: "8c7e971622d559d8f7049a7419b333355e055a7e0d7db371f701c2d760d74c52"),
            ModelFile(path: "Models/GigaAMCoreML/VAD.mlmodelc/metadata.json",
                      size: 2746, sha256: "2ca01ef4193f11f6018ee1e171485fb832fa6d09dd68b98162df3940443d8723"),
            ModelFile(path: "Models/GigaAMCoreML/VAD.mlmodelc/model.mil",
                      size: 244390, sha256: "eaa3c2b072d199b1fb97af82a2d966b75469053f27941fd3685f8159faaf5d38"),
            ModelFile(path: "Models/GigaAMCoreML/VAD.mlmodelc/weights/weight.bin",
                      size: 5698496, sha256: "2a02d1ebcd3fc65be1139e50a8e35b02d18e00472f423c1127abc0cb60524020"),
            ModelFile(path: "Models/GigaAMCoreML/tokens.json",
                      size: 9840, sha256: "1c8796c82f7ad3df2966e64228c71a893000a5b64428500f23bb8f2ea420b058"),
        ])

    public static let nemotronSharedFiles: [ModelFile] = [
        ModelFile(path: "Models/Nemotron3/config.json",
                  size: 74, sha256: "6af4f721e1fc33b9a701f041d04addc120af7a3867596833f79e71337c35296a"),
        ModelFile(path: "Models/Nemotron3/learnable_sil_emb.bin",
                  size: 2048, sha256: "d4417b3c0eabdf7c47032fac2b5b5a7ee83d819a6ddda8fd8eaf74e2b5cc4ac7"),
    ]

    public static let nemotron = ModelDescriptor(
        role: .voices, sourceRevision: "25a90f97f254428d4b30374b76af9c74fdee8327", ownerRevision: ownerRevision, files: nemotronSharedFiles + [
            ModelFile(path: "Models/Nemotron3/monolithic/v2/Nemotron3Diarizer_offline.mlmodelc/analytics/coremldata.bin",
                      size: 243, sha256: "491594df92282a4f2cef65e96d236e210a5c4627063e37e822ec858aaaad416d"),
            ModelFile(path: "Models/Nemotron3/monolithic/v2/Nemotron3Diarizer_offline.mlmodelc/coremldata.bin",
                      size: 758, sha256: "8b790c919c65744648c17290a26d3371e0e55db655310e7f8445080757b0bf08"),
            ModelFile(path: "Models/Nemotron3/monolithic/v2/Nemotron3Diarizer_offline.mlmodelc/model.mil",
                      size: 505274, sha256: "ea5673d9e9ec785e7c8fb628acd82f9f86214c46b6584eaacdb6faddcb3f0277"),
            ModelFile(path: "Models/Nemotron3/monolithic/v2/Nemotron3Diarizer_offline.mlmodelc/weights/weight.bin",
                      size: 198654080, sha256: "bab76e5f190d0e4a4e174e7fcb1e9beea58c6b2be56e665e2cac8fba6d10f7f1"),
        ])

    public static let fast128 = ModelDescriptor(
        role: .voices, sourceRevision: "25a90f97f254428d4b30374b76af9c74fdee8327", ownerRevision: ownerRevision, files: [
            ModelFile(path: "Models/Nemotron3/monolithic/v2/Nemotron3Diarizer_fast128.mlmodelc/analytics/coremldata.bin",
                      size: 243, sha256: "a71e06616a3ae7bddef06ce5dfc7fe523a286e489f63a8da2fc4f1e940d560a4"),
            ModelFile(path: "Models/Nemotron3/monolithic/v2/Nemotron3Diarizer_fast128.mlmodelc/coremldata.bin",
                      size: 758, sha256: "ebcca7245d8d774305752b9f2b79433ad1858f8a06df3b326e0ae6305d981d25"),
            ModelFile(path: "Models/Nemotron3/monolithic/v2/Nemotron3Diarizer_fast128.mlmodelc/model.mil",
                      size: 502794, sha256: "e7c029a46d9f327bec4c47fc34e5d32ee2cec9ce596950af0c403d05146b4ead"),
            ModelFile(path: "Models/Nemotron3/monolithic/v2/Nemotron3Diarizer_fast128.mlmodelc/weights/weight.bin",
                      size: 198590592, sha256: "e8c90d2d0e16787a420de6805fd5b7a95c116fac0163208b5bc4d8a9ae459ca4"),
        ])

    public static let sileroBundle = "Models/Silero/silero-vad-unified-256ms-v6.2.1.mlmodelc"
    public static let silero = ModelDescriptor(
        role: .voices, sourceRevision: "b419383c55c110e2c9271fa6ee0ea83d03c70d96", ownerRevision: ownerRevision, files: [
            ModelFile(path: "\(sileroBundle)/analytics/coremldata.bin",
                      size: 243, sha256: "8067594eb3126ab8318af507f0c00cabfed40d5fedb8a0ee5075dd02e903d909"),
            ModelFile(path: "\(sileroBundle)/coremldata.bin",
                      size: 625, sha256: "7db35a4fd995222a7fb0129713473b15d1462572ab4a2e5e4d56bcaad9e40f41"),
            ModelFile(path: "\(sileroBundle)/metadata.json",
                      size: 3335, sha256: "2740be542c611e1ba358e1849b4e265c65cdf0b17192767e1e5de86a31ac94d6"),
            ModelFile(path: "\(sileroBundle)/model.mil",
                      size: 176918, sha256: "c6a9d1bf22d413265da0a07a1d14151c3ea2fad296b3aa5859275b33ef1c3270"),
            ModelFile(path: "\(sileroBundle)/weights/weight.bin",
                      size: 882304, sha256: "53ecc8b5081146140ab654c89109cf001f2183abddd7a2411c5081feeffff063"),
        ])

    public static let echo = ModelDescriptor(
        role: .echo, sourceRevision: "4205430781c240397073d6f7bf676fb4c732fc12", ownerRevision: ownerRevision, files: [
            ModelFile(path: "Models/LocalVQE/localvqe-v1.2-1.3M-256ms.mlmodelc/analytics/coremldata.bin",
                      size: 243, sha256: "a072da4f7410510920656c84f8339fff4f5fc70216f22aecea1642b4cc858fe6"),
            ModelFile(path: "Models/LocalVQE/localvqe-v1.2-1.3M-256ms.mlmodelc/coremldata.bin",
                      size: 3525, sha256: "db6af400c5bd922a4e23e1e34157aa18ac959ee6b061a374cf628f7a3f1b8acf"),
            ModelFile(path: "Models/LocalVQE/localvqe-v1.2-1.3M-256ms.mlmodelc/model.mil",
                      size: 354661, sha256: "5bc5a8f22d9ce2880ed2bf014edb9b5b5050f86d88e9e7fba346d145fbfbf56f"),
            ModelFile(path: "Models/LocalVQE/localvqe-v1.2-1.3M-256ms.mlmodelc/weights/weight.bin",
                      size: 5189248, sha256: "1da2eb2865195ca42bed2733d23b3442ec8797a02208f98369ba43eed38ee829"),
        ])

    /// Downloaded directly from FluidInference/speaker-diarization-coreml in the background;
    /// kept out of `models` so core readiness and model-mirror tests remain unchanged.
    public static let voiceEmbeddingBundle = "Models/SpeakerDiarization/wespeaker_v2.mlmodelc"
    public static let voiceEmbedding = ModelDescriptor(
        role: .voices, sourceRevision: "7eab74f3463c736418d0eb10296261ae581146c9", files: [
            ModelFile(path: "\(voiceEmbeddingBundle)/analytics/coremldata.bin",
                      size: 243, sha256: "d2b1fcde6121aea3ff0e14c1dc50d09dacb0314a2e89156353c31804230a422f"),
            ModelFile(path: "\(voiceEmbeddingBundle)/coremldata.bin",
                      size: 359, sha256: "6feb2472a71fa9d8a84020c85206138a4f6261c565c9884bf518d59dd5838da7"),
            ModelFile(path: "\(voiceEmbeddingBundle)/metadata.json",
                      size: 2738, sha256: "ddc4858b4051254098015cd0b97080149839d697faf7b036f933190e70b26758"),
            ModelFile(path: "\(voiceEmbeddingBundle)/model.mil",
                      size: 706900, sha256: "2850f775d6ba659f01f616fed77ce6a45a25de3eb7e4bf3a4b07b658be4e13dd"),
            ModelFile(path: "\(voiceEmbeddingBundle)/weights/weight.bin",
                      size: 7243904, sha256: "34004f6798d35cad7071e2fdc67e63faaa782f53697e1cb49bcb452cf81ae151"),
        ])
}
