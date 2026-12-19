<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Vision Testing

## Real OCR recognition

The real-recognition suites `WorkspaceClockOCRIntegrationTestSuite` and
`ManualOCRRecognitionIntegrationTestSuite` remain enabled for local testing and
Xcode Cloud. GitHub Actions skips only these two suites because its hosted arm64
runner cannot execute Vision OCR; deterministic OCR configuration and service
integration tests continue to run there. Keep the real-recognition suites tagged
`.hard` to describe their framework requirements.

Run the manual OCR recognition test locally:

```sh
xcodebuild -project LDTX.xcodeproj -scheme LDTXModuleTests \
  -destination platform=macOS -derivedDataPath .derivedData \
  -only-testing:LDTXModuleTests/ManualOCRRecognitionIntegrationTestSuite test
```
