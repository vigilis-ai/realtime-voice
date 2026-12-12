# android — realtime-voice

The Kotlin client: the `android/realtimevoice` Gradle library (module `ai.vigilis.realtimevoice`),
built on WebRTC for Android and `AudioManager`. It implements the same contract as the Swift and
web engines (`../docs/CONTRACT.md`) and runs the same scenarios (`../docs/scenarios`). Section 5
(one response at a time, `ResponseGate`) matches the Swift engine rule for rule in behaviour; the
Android tests mirror the Swift ones.

Run the tests with `./gradlew test` from this folder.
