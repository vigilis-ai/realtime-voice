// Kotlin client of the realtime voice engine. Same contract as swift/: docs/CONTRACT.md.
plugins {
    alias(libs.plugins.android.library)
}

android {
    namespace = "ai.vigilis.realtimevoice"
    compileSdk = 37
    defaultConfig { minSdk = 29 }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    testOptions { unitTests.isReturnDefaultValues = true }
}

kotlin { jvmToolchain(17) }

// What the library compiles and runs with (tests included) is pinned in gradle.lockfile, so the
// security build (osv-scanner) can check it and a build that resolves anything else fails.
// Build tools (Android Lint, the Kotlin compiler) aren't locked: they never ship.
// After changing a version:
//   ./gradlew :realtimevoice:dependencies --write-locks
configurations.matching { it.name.endsWith("CompileClasspath") || it.name.endsWith("RuntimeClasspath") }
    .configureEach { resolutionStrategy.activateDependencyLocking() }

dependencies {
    api(libs.webrtc)
    implementation(libs.okhttp)
    implementation(libs.kotlinx.coroutines.android)
    testImplementation(libs.junit)
    testImplementation(libs.json)
}

// The shared scenarios (docs/scenarios) are test inputs: a changed scenario reruns ScenarioTest.
tasks.withType<Test>().configureEach {
    inputs.dir(rootProject.file("../docs/scenarios")).withPropertyName("scenarios")
}
