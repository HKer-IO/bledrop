plugins {
    id("com.android.application")
}

// The Play upload key lives outside the repository. Set these four in
// ~/.gradle/gradle.properties (see docs/play-store.md), or as environment variables
// with the same names in capitals and `_` for `.` (SIDEPASS_UPLOAD_KEYSTORE, ...).
// Without them a release build is unsigned, which is fine for everything but Play.
fun uploadSetting(name: String): String? =
    (findProperty(name) as String?) ?: System.getenv(name.uppercase().replace('.', '_'))

val uploadKeystore = uploadSetting("sidepass.upload.keystore")

android {
    namespace = "org.bledrop.app"
    compileSdk = 36

    defaultConfig {
        applicationId = "org.bledrop.app"
        minSdk = 29
        targetSdk = 36
        versionCode = 1
        versionName = "0.1.0"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    signingConfigs {
        if (uploadKeystore != null) {
            create("upload") {
                storeFile = file(uploadKeystore)
                storePassword = uploadSetting("sidepass.upload.storePassword")
                keyAlias = uploadSetting("sidepass.upload.keyAlias")
                keyPassword = uploadSetting("sidepass.upload.keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // Off: the app is small already, and R8 would need keep rules for the JNI
            // bridge (org.bledrop.Core) and the widget.
            isMinifyEnabled = false
            if (uploadKeystore != null) signingConfig = signingConfigs.getByName("upload")
        }
    }
}

// The Open-source licenses screen's text (scripts/third-party-licenses.py): the Rust crates
// in the core and the libraries of the release build, each with its license notice.
abstract class ThirdPartyLicenses : DefaultTask() {
    @get:Input abstract val libraries: ListProperty<String>
    @get:InputFile abstract val script: RegularFileProperty
    @get:OutputDirectory abstract val outputDir: DirectoryProperty
    @get:Inject abstract val exec: ExecOperations

    @TaskAction
    fun run() {
        val list = temporaryDir.resolve("libraries.txt")
        list.writeText(libraries.get().joinToString("\n"))
        exec.exec {
            commandLine("python3", script.get().asFile.path, "--maven", list.path,
                "--out", outputDir.get().file("third_party_licenses.txt").asFile.path)
        }
    }
}

val thirdPartyLicenses = tasks.register<ThirdPartyLicenses>("thirdPartyLicenses") {
    script.set(rootDir.resolve("../../scripts/third-party-licenses.py"))
    libraries.set(provider {
        configurations.getByName("releaseRuntimeClasspath").incoming.resolutionResult.allComponents
            .mapNotNull { it.id as? org.gradle.api.artifacts.component.ModuleComponentIdentifier }
            .map { "${it.group}:${it.module}:${it.version}" }
            .distinct().sorted()
    })
    // Cargo.lock can change without a library list change.
    inputs.file(rootDir.resolve("../core/Cargo.lock"))
}

androidComponents {
    onVariants { variant ->
        variant.sources.assets?.addGeneratedSourceDirectory(thirdPartyLicenses, ThirdPartyLicenses::outputDir)
    }
}

dependencies {
    implementation(project(":"))
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
    implementation("androidx.appcompat:appcompat:1.8.0")
    implementation("com.google.android.material:material:1.14.0")
    testImplementation("junit:junit:4.13.2")
}
