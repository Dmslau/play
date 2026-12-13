# BeatNet model notice

Coda includes MeloX's Core ML conversion of the generic BeatNet model by
Mojtaba Heydari, compiled to `Sources/Coda/Core/Player/AutoMix/BeatNet/BeatNetBDA.mlmodelc`
with `xcrun coremlcompiler compile`.

- Source: https://github.com/mjhydri/BeatNet
- Conversion: https://github.com/youshen2/MeloX at `8dc1142308582a4e26e11598bd0d26e6418365a9`
  (`src/MeloX/Resources/Models/BeatNet/BeatNetBDA.mlpackage`)
- Paper: “BeatNet: CRNN and Particle Filtering for Online Joint Beat,
  Downbeat, Tempo and Meter Tracking”
- Original model license: Creative Commons Attribution 4.0 International
  (CC BY 4.0)
- Changes (by MeloX): the PyTorch network was exported as a fixed 32-second
  Core ML ML Program with FP16 compute precision. The model returns beat and
  downbeat activation probabilities; feature extraction and temporal decoding
  run in Coda's adaptation of MeloX's AutoMix analyzer. Coda only recompiled
  the package; the weights are unchanged.

The full license text is available at:
https://creativecommons.org/licenses/by/4.0/legalcode
