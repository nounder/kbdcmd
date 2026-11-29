// Derived from FluidInference/parakeet-tdt-0.6b-v3-coreml at the revision below.
// Hashes are SHA-256 of the file contents, including files tracked with Git LFS.
// Update the revision and file inventory together when changing the model.
enum ParakeetModelManifest {
  static let revision = "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe"

  static func files(for precision: ParakeetEncoderPrecision) -> [ModelArtifact] {
    let roots = Set(ParakeetModelFiles.required(precision: precision))
    return artifacts.filter { file in
      file.path.split(separator: "/").first.map { roots.contains(String($0)) } ?? false
    }
  }

  private static let artifacts: [ModelArtifact] = [
    ModelArtifact(
      path: "Decoder.mlmodelc/analytics/coremldata.bin", byteSize: 243,
      sha256: "4238c4e81ecd0dc94bd7dfbb60f7e2cc824107c1ffe0387b8607b72833dba350"),
    ModelArtifact(
      path: "Decoder.mlmodelc/coremldata.bin", byteSize: 554,
      sha256: "18647af085d87bd8f3121c8a9b4d4564c1ede038dab63d295b4e745cf2d7fb99"),
    ModelArtifact(
      path: "Decoder.mlmodelc/metadata.json", byteSize: 3427,
      sha256: "a39e93cd8371b8ded92635c7804fcd0590f0d1dd9415c6d19a0484be073077d9"),
    ModelArtifact(
      path: "Decoder.mlmodelc/model.mil", byteSize: 13110,
      sha256: "ef2a0a281695398a62fde86ac269c68f73d5b578d7ed3b31f2ba91a2d1ea1f35"),
    ModelArtifact(
      path: "Decoder.mlmodelc/weights/weight.bin", byteSize: 23604992,
      sha256: "48adf0f0d47c406c8253d4f7fef967436a39da14f5a65e66d5a4b407be355d41"),
    ModelArtifact(
      path: "Encoder.mlmodelc/analytics/coremldata.bin", byteSize: 243,
      sha256: "42e638870d73f26b332918a3496ce36793fbb413a81cbd3d16ba01328637a105"),
    ModelArtifact(
      path: "Encoder.mlmodelc/coremldata.bin", byteSize: 485,
      sha256: "d48034a167a82e88fc3df64f60af963ab3983538271175b8319e7d5720a0fb86"),
    ModelArtifact(
      path: "Encoder.mlmodelc/metadata.json", byteSize: 2921,
      sha256: "da24da9cca943fb29d7fa8e376d57fca7cb3aa08ca51b956b0b0e56813f087e9"),
    ModelArtifact(
      path: "Encoder.mlmodelc/model.mil", byteSize: 959769,
      sha256: "ed7b19156ca29fa7dfd6891deb9fda4b0e8893f68597c985d135736546a43808"),
    ModelArtifact(
      path: "Encoder.mlmodelc/weights/weight.bin", byteSize: 445187200,
      sha256: "e2020f323703477a5b21d7c2d282c403e371afb5962e79877e3033e73ba6f421"),
    ModelArtifact(
      path: "EncoderInt4.mlmodelc/analytics/coremldata.bin", byteSize: 243,
      sha256: "c296e0229ab5e32412fda92f8dcf47f0e63f0c34e343c0e2654f6c37649d2d79"),
    ModelArtifact(
      path: "EncoderInt4.mlmodelc/coremldata.bin", byteSize: 512,
      sha256: "3e6539cd5d5f1c3bd5a01921cd94af85eab609d49d47e1436a16faac958754d6"),
    ModelArtifact(
      path: "EncoderInt4.mlmodelc/metadata.json", byteSize: 2954,
      sha256: "77cc9bf9b66724b1d8f10d10cc963894136c7f5768746df2967261bd75146423"),
    ModelArtifact(
      path: "EncoderInt4.mlmodelc/model.mil", byteSize: 874445,
      sha256: "e01525a428acf1c62ae952f6951c80d8608c1164394eed547fb37c03886510ff"),
    ModelArtifact(
      path: "EncoderInt4.mlmodelc/weights/weight.bin", byteSize: 297912320,
      sha256: "6fcf5596562948c7482e116bdb3f364279bed970893b86737b67fe89f36367d9"),
    ModelArtifact(
      path: "JointDecisionv3.mlmodelc/analytics/coremldata.bin", byteSize: 243,
      sha256: "26def4bf73dd56d29dee21c8ef97cb8969e62f6120ed1adc91e46828e2737b6c"),
    ModelArtifact(
      path: "JointDecisionv3.mlmodelc/coremldata.bin", byteSize: 521,
      sha256: "f5fc08b741400f0088492c9e839418b1e18522f19cba28d361dd030c5f398342"),
    ModelArtifact(
      path: "JointDecisionv3.mlmodelc/metadata.json", byteSize: 3453,
      sha256: "d9307211b9a37e0f0ac260c7660b1571a3de25841035cfdf9b58fd40425f890f"),
    ModelArtifact(
      path: "JointDecisionv3.mlmodelc/model.mil", byteSize: 11775,
      sha256: "be60732943389a047175111a83f8839f3eb39d4803adafa828a0871b2f39818d"),
    ModelArtifact(
      path: "JointDecisionv3.mlmodelc/weights/weight.bin", byteSize: 12642764,
      sha256: "4e0e63d840032f7f07ddb1d64446051166281e5491bf22da8a945c41f6eedb3e"),
    ModelArtifact(
      path: "Preprocessor.mlmodelc/analytics/coremldata.bin", byteSize: 243,
      sha256: "c9beeb989c8d66f8be11df59bc6df277ec76cee404f6865b46243835ef562f6d"),
    ModelArtifact(
      path: "Preprocessor.mlmodelc/coremldata.bin", byteSize: 486,
      sha256: "dbde3f2300842c1fd51ef3ff948a0bcffe65ffd2dca10707f2509f32c1d65b1d"),
    ModelArtifact(
      path: "Preprocessor.mlmodelc/metadata.json", byteSize: 2841,
      sha256: "2a98699e22d279dd37fa1d238aeb1c6db1df0d6fad687775324157689d8f3acf"),
    ModelArtifact(
      path: "Preprocessor.mlmodelc/model.mil", byteSize: 28181,
      sha256: "4b8518a956450fec57f06c2a21bdffc26973f7f1fa6842fb38fe917f896b6b93"),
    ModelArtifact(
      path: "Preprocessor.mlmodelc/weights/weight.bin", byteSize: 491072,
      sha256: "129b76e3aeafa8afa3ea76d995b964b145fe83700d579f6ff42c4c38fa0968ea"),
    ModelArtifact(
      path: "parakeet_vocab.json", byteSize: 151122,
      sha256: "7ec60e05f1b24480736ec0eed40900f4626bce1fa9a60fd700ec7e2a59198735"),
  ]
}
