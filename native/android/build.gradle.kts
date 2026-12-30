plugins {
    // Version comes from an app that includes this library or bledrop's own settings when built alone.
    id("com.android.library")
}

android {
    namespace = "org.bledrop"
    compileSdk = 36

    defaultConfig {
        minSdk = 29
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.10.2")
}

// The Rust core (`native/core`) that `org.bledrop.Core` loads is built by `scripts/android-core.sh`
// into src/main/jniLibs, which git does not hold. Built from bledrop's own Gradle project (the
// Sidepass app), every packaging of the library runs it first: cargo rebuilds only what changed,
// so a stale core can no longer ship, as it once did when every v3 files check failed on the
// phone and each share went v2. A project that includes this library and never calls
// `Core` skips it and needs no Rust. Unit tests never load the core and do not run it.
val buildsCore = rootProject.projectDir == projectDir
val bledropCore = tasks.register<Exec>("bledropCore") {
    description = "Builds the Rust core into src/main/jniLibs (scripts/android-core.sh)."
    val root = projectDir.resolve("../..").canonicalFile
    commandLine("bash", root.resolve("scripts/android-core.sh").path)
    // The SDK Gradle uses, local.properties' sdk.dir included, so the script finds its NDK too.
    val sdk = androidComponents.sdkComponents.sdkDirectory
    doFirst { if (System.getenv("ANDROID_HOME") == null) environment("ANDROID_HOME", sdk.get().asFile.path) }
    // Cargo decides what is up to date; Gradle would only guess from a list of inputs.
    outputs.upToDateWhen { false }
}
if (buildsCore) {
    tasks.matching { it.name.contains("JniLib") }.configureEach { dependsOn(bledropCore) }
}
