// SHA-256 of the compiled model and tokenizer files at this revision.
enum CohereNanoManifest {
  static let repo = "FluidInference/cohere-transcribe-2.0-nano-coreml"
  static let revision = "98f452ae43451bd13c66d9a9ef697f439c5e8a61"
  static let files: [ModelArtifact] = [
    ModelArtifact(
      path: "alignment_tokenizer.json", byteSize: 1639617,
      sha256: "f8cc0473d6eddf38289a2084c3a12bbf211911ff95819fe5f3ee43c113bb1587"),
    ModelArtifact(
      path: "cohere_alignment_head.mlmodelc/analytics/coremldata.bin", byteSize: 243,
      sha256: "80194757ad5bf93ade57a102ee9c1dd9af4537eb0d7090d47fcd88b0c2100f4f"),
    ModelArtifact(
      path: "cohere_alignment_head.mlmodelc/coremldata.bin", byteSize: 738,
      sha256: "3477c0b78200a83872070a506e9dd0ab75118866750d23a3dccd5e35e4960abe"),
    ModelArtifact(
      path: "cohere_alignment_head.mlmodelc/metadata.json", byteSize: 3485,
      sha256: "55194e468d8359eb432a81b07a4cabe459aeaac8b75d777457e10eb862c206b3"),
    ModelArtifact(
      path: "cohere_alignment_head.mlmodelc/model.mil", byteSize: 55308,
      sha256: "7574ddbac4741b9bcd635998a5f2f1111e0d191db3e5e971de5c6fc900e54561"),
    ModelArtifact(
      path: "cohere_alignment_head.mlmodelc/weights/weight.bin", byteSize: 53796416,
      sha256: "f7d7d7f7b0554a406c1955d85b8a018df8e9460b08c18aae1d60f19a93540f2e"),
    ModelArtifact(
      path: "cohere_decoder_cache_external_v4.mlmodelc/analytics/coremldata.bin", byteSize: 243,
      sha256: "a41164899ccfa5303fe62d87796f4bf5df43bb415d72abc46f7b88c8b9d0cb08"),
    ModelArtifact(
      path: "cohere_decoder_cache_external_v4.mlmodelc/coremldata.bin", byteSize: 1127,
      sha256: "00c43be36ed504cc3a3b32c1e7b16e8ed41c9d8e55fdcf4a16f7def5a191cbba"),
    ModelArtifact(
      path: "cohere_decoder_cache_external_v4.mlmodelc/metadata.json", byteSize: 8703,
      sha256: "75d4b5b4eaa8b5f590ec34092cb14fbf9b48de09f726930c09ddceb14c357008"),
    ModelArtifact(
      path: "cohere_decoder_cache_external_v4.mlmodelc/model.mil", byteSize: 193766,
      sha256: "e01bc229146924fb5a8f5aa72f104dfd263ebe360189cc4a99815296ce29d386"),
    ModelArtifact(
      path: "cohere_decoder_cache_external_v4.mlmodelc/weights/weight.bin", byteSize: 167981120,
      sha256: "466109cd7329c4c821a9dcd6fe100280aa07a64c7f2882a40788243d6403417f"),
    ModelArtifact(
      path: "cohere_encoder_v3.mlmodelc/analytics/coremldata.bin", byteSize: 243,
      sha256: "c467108ec9242bedfdc18019cd433fd7af1aeaeee579b1ca7282f7cb78cc0287"),
    ModelArtifact(
      path: "cohere_encoder_v3.mlmodelc/coremldata.bin", byteSize: 758,
      sha256: "a8a91233101c67e7cf5b20651960075b78cb84ddfefe5ddcbf2ff364c1505192"),
    ModelArtifact(
      path: "cohere_encoder_v3.mlmodelc/metadata.json", byteSize: 3600,
      sha256: "35483b73da322692e7900ed793e8aa8430a89da6bc436f021fee4d32a2e4a5ab"),
    ModelArtifact(
      path: "cohere_encoder_v3.mlmodelc/model.mil", byteSize: 1276775,
      sha256: "f3e39a468d1056b3aaab655dc1d4a56fc51052c50f5ca75c647e4e72e7b1461a"),
    ModelArtifact(
      path: "cohere_encoder_v3.mlmodelc/weights/weight.bin", byteSize: 359977728,
      sha256: "6c7432dab450c7ada136c3b7efaceaac68cbddfba32c0cf664b07e79c8229475"),
    ModelArtifact(
      path: "vocab.json", byteSize: 322131,
      sha256: "43439bf10b6818ed8df748a119abd0c8bd8d4d783baf5fa470d3a16903311076"),
  ]
}
